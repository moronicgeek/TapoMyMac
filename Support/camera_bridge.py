"""Local worker for camera I/O. Reads one request from stdin as JSON."""

import asyncio
import base64
from contextvars import ContextVar
from datetime import datetime, timedelta, timezone
from ipaddress import IPv4Address
import json
import math
import os
from pathlib import Path
import re
import sys
import threading
import time
from urllib.parse import quote, unquote, urlsplit, urlunsplit

OUTPUT = sys.stdout
STOP = threading.Event()
WORKER = ContextVar("camera_worker", default=None)
TOPICS = {
    "RuleEngine/CellMotionDetector/Motion": ("motion", "IsMotion"),
    "RuleEngine/PeopleDetector/People": ("person", "IsPeople"),
    "RuleEngine/CellMotionDetector/People": ("person", "IsPeople"),
    "VideoSource/MotionAlarm": ("motion", "State"),
    "RuleEngine/MotionRegionDetector/Motion": ("motion", "State"),
    "RuleEngine/MyRuleDetector/PeopleDetect": ("person", "State"),
}


def send(kind, **fields):
    worker = WORKER.get()
    message = json.dumps({"kind": kind, **fields})
    if worker is None:
        print(message, file=OUTPUT, flush=True)
    else:
        worker[1](message)


def stop_signal():
    worker = WORKER.get()
    return STOP if worker is None else worker[0]


def wait_for_close():
    while os.read(sys.stdin.fileno(), 1024):
        pass
    STOP.set()


def timestamp(value):
    if not value:
        return None
    if isinstance(value, str):
        try:
            value = datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return None
    if not isinstance(value, datetime):
        return None
    return value.replace(tzinfo=value.tzinfo or timezone.utc).timestamp()


def lease_deadline(reply):
    now = timestamp(getattr(reply, "CurrentTime", None))
    end = timestamp(getattr(reply, "TerminationTime", None))
    remaining = end - now if now is not None and end is not None else 60
    return time.monotonic() + max(1, remaining - 15)


def event_identity(topic, message):
    # Source and Key are separate lists in an ONVIF property message.
    identifiers = []
    for section in ("Source", "Key"):
        items = message.findall(f".//{{*}}{section}/{{*}}SimpleItem")
        identifiers.append(tuple(sorted((item.get("Name", ""), item.get("Value", "")) for item in items)))
    return (topic, *identifiers)


def video_source(identity):
    fields = dict(identity[1])
    for name in ("VideoSource", "VideoSourceToken", "VideoSourceConfigurationToken", "VideoSourceConfiguration"):
        if fields.get(name):
            return fields[name]
    return None


def emit_events(reply, parser, active_sources, *, dual_lens=False):
    notices = getattr(reply, "NotificationMessage", None) or []
    topics = parser.get_extracted_texts("topic", len(notices))
    camera_now = timestamp(getattr(reply, "CurrentTime", None))
    offset = time.time() - camera_now if camera_now is not None else 0
    for topic, notice in zip(topics, notices):
        topic = "/".join(segment.strip().split(":", 1)[-1] for segment in (topic or "").split("/"))
        event = TOPICS.get(topic)
        if event is None and re.fullmatch(r"RuleEngine/VMD3/vmd3_video_[1-9][0-9]*", topic):
            event = ("motion", "active")
        if event is None:
            continue
        kind, field = event
        for message in getattr(notice.Message, "_value_1", None) or []:
            value = next((
                item.get("Value", "").strip().lower()
                for item in message.findall(".//{*}Data/{*}SimpleItem")
                if item.get("Name") == field
            ), "")
            if message.get("PropertyOperation") == "Deleted":
                value = "false"
            if value not in {"true", "false", "1", "0"}:
                continue
            identity = event_identity(topic, message)
            sources = active_sources.setdefault(kind, set())
            if value in {"true", "1"}:
                sources.add(identity)
            else:
                sources.discard(identity)
            fields = {}
            if dual_lens and kind == "person":
                # A second source can start while the camera-wide alarm is already active.
                fields["source"] = video_source(identity)
                fields["personSources"] = sorted({token for item in sources if (token := video_source(item))})
            send(
                "event",
                **fields,
                detection=kind,
                active=bool(sources),
                timestamp=timestamp(message.get("UtcTime")),
                clockOffset=offset,
            )


def authorization_failed(error):
    reason = str(error).lower()
    return any(term in reason for term in ("notauthorized", "not authorized", "unauthorized", "401"))


def local_network_failed(error):
    reason = str(error).lower()
    return any(term in reason for term in (
        "operation not permitted", "permission denied", "network is down", "network is unreachable", "no route to host",
    ))


def safe_failure_detail(error):
    from zeep.exceptions import Fault

    cause = getattr(error, "original_exception", error)
    status = getattr(cause, "status_code", None)
    if isinstance(status, int) and 100 <= status <= 599:
        return f"HTTP {status}"
    if isinstance(cause, Fault):
        return next((code for code in (
            "ResourceUnknown", "InvalidArgVal", "ActionNotSupported", "UnableToGetMessages",
            "MaxPullPoints", "InvalidTimeout", "MessageLimit", "SubscriptionExpired",
        ) if code.lower() in str(error).lower()), "camera returned a SOAP fault")
    error_type = type(cause).__name__
    if error_type in {"ConnectTimeout", "ReadTimeout", "TimeoutError"}:
        return "connection timed out"
    if error_type in {"XMLSyntaxError", "XMLParseError", "ValidationError"}:
        return "camera response could not be parsed"
    if error_type == "ConnectionError":
        code = re.search(r"\[Errno (\d{1,3})\]", str(error))
        return f"socket error {code[1]}" if code else "camera connection dropped"
    return error_type


def subscription_clients(camera, response, host, setup_port):
    reference = getattr(response, "SubscriptionReference", None)
    endpoint = getattr(reference, "Address", None)
    address = getattr(endpoint, "_value_1", endpoint)
    if isinstance(address, str):
        url = urlsplit(address)
        if url.username is not None or url.password is not None:
            raise ValueError("The camera returned an invalid subscription address.")
        if url.scheme == "http" and url.hostname == host and url.port not in (None, setup_port):
            # Tapo may host each pull point on its own port on the camera.
            from onvif.services.events.pullpoint import PullPoint
            from onvif.services.events.subscription import Subscription
            from onvif.utils.plugins import ReferenceParametersPlugin

            parameters = getattr(getattr(reference, "ReferenceParameters", None), "_value_1", None)
            options = dict(camera.common_args)
            if parameters:
                options["plugins"] = [*(options["plugins"] or []), ReferenceParametersPlugin(parameters)]
            return Subscription(xaddr=address, **options), PullPoint(xaddr=address, **options)

    return camera.subscription(response), camera.pullpoint(response)


def onvif_port(request):
    # EZVIZ stores the RTSP port separately from its ONVIF service on port 80.
    return 80 if request.get("cameraKind") == "ezviz" else request["port"]


def watch(request, test=False):
    from onvif import CacheMode, ONVIFClient, ONVIFOperationException, ONVIFParser
    from zeep.exceptions import Fault

    port = onvif_port(request)
    ezviz_test = test and request.get("cameraKind") == "ezviz"
    backoff = 1
    explicit_lease = True
    while not stop_signal().is_set():
        manager = None
        connected = False
        stage = "connect to the ONVIF device"
        try:
            parser = ONVIFParser(extract_xpaths={
                "topic": ".//{http://docs.oasis-open.org/wsn/b-2}Topic"
            })
            camera = ONVIFClient(
                request["host"], port, request["username"],
                request["password"], plugins=[parser], timeout=12, cache=CacheMode.MEM,
            )
            events = camera.events()
            stage = "start the ONVIF event subscription"
            if explicit_lease:
                try:
                    reference = events.CreatePullPointSubscription(InitialTerminationTime="PT120S")
                except ONVIFOperationException as error:
                    cause = error.original_exception
                    if authorization_failed(error) or not (
                        isinstance(cause, Fault) or getattr(cause, "status_code", None) in (400, 500)
                    ):
                        raise
                    explicit_lease = False
                    reference = events.CreatePullPointSubscription()
            else:
                reference = events.CreatePullPointSubscription()
            manager, pullpoint = subscription_clients(camera, reference, request["host"], port)
            deadline = lease_deadline(reference)
            active_sources = {}
            while not stop_signal().is_set():
                if explicit_lease and time.monotonic() >= deadline:
                    try:
                        stage = "renew the ONVIF event subscription"
                        deadline = lease_deadline(manager.Renew(TerminationTime="PT120S"))
                    except ONVIFOperationException as error:
                        if isinstance(error.original_exception, Fault) and not authorization_failed(error):
                            explicit_lease = False
                        raise
                before = time.monotonic()
                stage = "read messages from the ONVIF event subscription"
                reply = pullpoint.PullMessages(Timeout="PT5S", MessageLimit=20)
                if stop_signal().is_set():
                    return
                if ezviz_test:
                    send("eventStatus", message="Alerts: ONVIF subscription connected. Trigger a detection to verify alerts.")
                    return
                if not connected:
                    send("status", message="Connected")
                    connected = True
                    backoff = 1
                if test:
                    return
                emit_events(reply, parser, active_sources, dual_lens=request.get("dualLens") is True)
                stop_signal().wait(max(0, 0.25 - (time.monotonic() - before)))
        except Exception as error:
            if stop_signal().is_set():
                return
            if (
                explicit_lease and not connected
                and isinstance(error, ONVIFOperationException) and error.operation == "PullMessages"
                and not authorization_failed(error) and not local_network_failed(error)
            ):
                explicit_lease = False
                continue
            if authorization_failed(error):
                message = "Camera login failed. Check the ONVIF account username and password."
            elif local_network_failed(error):
                message = "Camera network access failed. Check Local Network permission and your Wi-Fi connection."
            else:
                detail = safe_failure_detail(error)
                message = f"Could not {stage}" + (f" ({detail})." if detail else ".")
            if test:
                if ezviz_test:
                    send("eventStatus", message=f"Alerts: {message}")
                else:
                    send("error", message=message)
                return
            send("status", message=f"Reconnecting · {message}")
        finally:
            if manager is not None:
                try:
                    manager.Unsubscribe()
                except Exception:
                    pass
        stop_signal().wait(backoff)
        backoff = min(backoff * 2, 30)


def find_recordings(camera, event):
    try:
        entries = camera.getRecordingsUTC(int(event - 3600), int(event + 3600))
    except Exception:
        entries = []
    if matching_interval(entries, event) is not None:
        return entries
    days = {
        datetime.fromtimestamp(event + offset, zone).strftime("%Y%m%d")
        for offset in (-3600, 0, 3600)
        for zone in (None, timezone.utc)
    }
    for day in sorted(days):
        try:
            entries = (entries or []) + (camera.getRecordings(day) or [])
        except Exception:
            continue
    return entries


def intervals(value):
    if isinstance(value, dict):
        for start, end in (("startTime", "endTime"), ("start_time", "end_time")):
            if start in value and end in value:
                try:
                    yield int(value[start]), int(value[end])
                except (ValueError, TypeError):
                    pass
                return
        for child in value.values():
            yield from intervals(child)
    elif isinstance(value, list):
        for child in value:
            yield from intervals(child)


def matching_interval(entries, event):
    matches = {(start, end) for start, end in intervals(entries) if start <= event < end}
    return next(iter(matches)) if len(matches) == 1 else None


async def transfer_recording(downloader):
    async for _ in downloader.download():
        if stop_signal().is_set():
            return


def download_clip(request, *, transfer=None):
    from pytapo import Tapo
    from pytapo.media_stream.downloader import Downloader

    # PyTapo's synchronous control calls run their own event loop.
    send("status", message="Signing in for SD-card playback…")
    camera = Tapo(
        request["host"], request["username"], request["password"],
        cloudPassword=request["playbackPassword"], printDebugInformation=False,
    )
    correction = camera.getTimeCorrection() or 0
    event = request["eventTime"] - correction
    deadline = time.monotonic() + 150
    while not stop_signal().is_set():
        interval = matching_interval(find_recordings(camera, event), event)
        if interval is not None and interval[1] < time.time() - correction - Downloader.FRESH_RECORDING_TIME_SECONDS:
            break
        if time.monotonic() >= deadline:
            send("error", message="No finished SD-card recording matches this alert.")
            return
        send("status", message="Waiting for recording…")
        stop_signal().wait(4)
    if stop_signal().is_set():
        return
    folder = Path(request["output"])
    send("status", message="Downloading recording…")
    if transfer is None:
        downloader = Downloader(
            camera, *interval, correction, str(folder), padding=0,
            overwriteFiles=False, window_size=50, fileName="recording.mp4", stall_timeout=30,
        )
        asyncio.run(transfer_recording(downloader))
        clips = list(folder.glob("*.mp4"))
    else:
        clips = asyncio.run(transfer(camera, *interval, folder))
    if stop_signal().is_set():
        return
    if len(clips) != 1 or clips[0].stat().st_size == 0:
        send("error", message="The camera did not return a playable clip.")
    else:
        send("clip", message=clips[0].name)


def onvif_video_profiles(service, media2, ptz=False, all_sources=False):
    if media2:
        types = ["VideoSource", "VideoEncoder"] + (["PTZ"] if ptz else [])
        profiles = service.GetProfiles(Type=types)
    else:
        profiles = service.GetProfiles()
    video = []
    for profile in profiles or []:
        if media2:
            config = getattr(profile, "Configurations", None)
            encoder = getattr(config, "VideoEncoder", None)
            source = getattr(config, "VideoSource", None)
            ptz_config = getattr(config, "PTZ", None)
        else:
            encoder = getattr(profile, "VideoEncoderConfiguration", None)
            source = getattr(profile, "VideoSourceConfiguration", None)
            ptz_config = getattr(profile, "PTZConfiguration", None)
        resolution = getattr(encoder, "Resolution", None)
        if getattr(profile, "token", None) and resolution:
            video.append((resolution.Width * resolution.Height,
                          getattr(source, "SourceToken", None), profile.token, ptz_config))
    if not video or all_sources:
        return video
    # Quality and PTZ must address the same video source on multi-channel devices.
    first_source = video[0][1]
    return [item for item in video if item[1] == first_source]


def onvif_stream_uri(request, high_quality):
    from onvif import CacheMode, ONVIFClient, ONVIFOperationException

    camera = ONVIFClient(request["host"], request["port"], request["username"],
                         request["password"], timeout=8, cache=CacheMode.MEM)
    for media2 in (False, True):
        try:
            service = camera.media2() if media2 else camera.media()
            video = onvif_video_profiles(service, media2)
            if not video:
                continue
            select = max if high_quality else min
            token = select(video, key=lambda item: item[0])[2]
            if media2:
                return service.GetStreamUri(Protocol="RTSP", ProfileToken=token)
            return service.GetStreamUri(
                StreamSetup={"Stream": "RTP-Unicast", "Transport": {"Protocol": "RTSP"}},
                ProfileToken=token,
            ).Uri
        except ONVIFOperationException as error:
            if media2 or authorization_failed(error) or local_network_failed(error):
                raise
    raise ValueError("No ONVIF video profiles")


PTZ_DIRECTIONS = {
    "left": ("PanTilt", "x", -1), "up": ("PanTilt", "y", 1),
    "down": ("PanTilt", "y", -1), "right": ("PanTilt", "x", 1),
    "zoomOut": ("Zoom", "x", -1), "zoomIn": ("Zoom", "x", 1),
}
PTZ_PULSE = timedelta(milliseconds=350)


def ptz_moves(options, *, reverse_pan_tilt=False):
    moves = {}
    for operation, space_kind, fraction in (
        ("relative", "Relative{}TranslationSpace", 0.1),
        ("continuous", "Continuous{}VelocitySpace", 0.5),
    ):
        for direction, (component, axis, sign) in PTZ_DIRECTIONS.items():
            if direction in moves:
                continue
            if reverse_pan_tilt and component == "PanTilt":
                sign = -sign
            spaces = getattr(options.Spaces, space_kind.format(component), None) or []
            # Prefer the normalized ONVIF space over vendor-specific units.
            for space in sorted(spaces, key=lambda space: not space.URI.endswith("GenericSpace")):
                axes = {"x": space.XRange}
                if component == "PanTilt":
                    axes["y"] = space.YRange
                if not all(bounds.Min <= 0 <= bounds.Max for bounds in axes.values()):
                    continue
                limit = axes[axis].Max if sign > 0 else axes[axis].Min
                if limit == 0 or not math.isfinite(limit):
                    continue
                vector = dict.fromkeys(axes, 0)
                vector[axis] = limit * fraction
                vector["space"] = space.URI
                moves[direction] = (operation, {component: vector})
                break
    return moves


def find_onvif_ptz(request):
    from onvif import CacheMode, ONVIFClient, ONVIFOperationException

    camera = ONVIFClient(request["host"], onvif_port(request), request["username"],
                         request["password"], timeout=4, cache=CacheMode.MEM)
    # A C575D has one motorized head. Its PTZ configuration can be on a
    # different profile from the fixed wide-angle video source.
    dual_lens = request.get("cameraKind") == "tapo" and request.get("dualLens") is True
    for media2 in (False, True):
        try:
            service = camera.media2() if media2 else camera.media()
            profiles = onvif_video_profiles(service, media2, ptz=True, all_sources=dual_lens)
        except ONVIFOperationException as error:
            if media2 or authorization_failed(error) or local_network_failed(error):
                raise
            continue
        for _, _, profile_token, config in profiles:
            if not getattr(config, "token", None):
                continue
            ptz = camera.ptz()
            try:
                options = ptz.GetConfigurationOptions(ConfigurationToken=config.token)
            except ONVIFOperationException as error:
                if not dual_lens or authorization_failed(error) or local_network_failed(error):
                    raise
                continue
            # The C575D telephoto head moves opposite to the generic axis signs.
            moves = ptz_moves(options, reverse_pan_tilt=dual_lens)
            if dual_lens and not any("PanTilt" in vector for _, vector in moves.values()):
                continue
            if moves:
                return ptz, profile_token, options, moves
        if profiles and not dual_lens:
            break
    return None


def perform_ptz_move(capabilities, direction):
    ptz, profile_token, options, moves = capabilities
    operation, vector = moves[direction]
    if operation == "relative":
        ptz.RelativeMove(ProfileToken=profile_token, Translation=vector)
        return
    timeout = getattr(options, "PTZTimeout", None)
    duration = max(timeout.Min, min(PTZ_PULSE, timeout.Max)) if timeout else PTZ_PULSE
    try:
        ptz.ContinuousMove(ProfileToken=profile_token, Velocity=vector, Timeout=duration)
        time.sleep(min(PTZ_PULSE, duration).total_seconds())
    finally:
        ptz.Stop(ProfileToken=profile_token, PanTilt="PanTilt" in vector, Zoom="Zoom" in vector)


def onvif_ptz(request):
    from onvif import ONVIFOperationException

    capabilities = find_onvif_ptz(request)
    if capabilities is None:
        return
    moves = capabilities[3]
    send("ptzCapabilities", ptzDirections=list(moves))
    for line in sys.stdin.buffer:
        direction = json.loads(line).get("direction")
        if direction not in moves:
            send("ptzError", message="This movement is unavailable on this camera.")
            continue
        try:
            perform_ptz_move(capabilities, direction)
        except ONVIFOperationException:
            send("ptzError", message="The camera did not complete the PTZ command.")
        else:
            send("ptzComplete")


def test_ezviz_connection(request):
    try:
        streaming = live_view(request, test=True)
    except ModuleNotFoundError:
        raise
    except Exception as error:
        if not stop_signal().is_set():
            send("error", message=ezviz_stream_error(error))
        streaming = False
    if stop_signal().is_set():
        return
    watch(request, test=True)
    if not streaming or stop_signal().is_set():
        return
    try:
        capabilities = find_onvif_ptz(request)
    except Exception as error:
        if authorization_failed(error):
            result = "ONVIF rejected the camera account."
        elif "connection refused" in str(error).lower():
            result = "The camera refused the ONVIF connection on port 80."
        elif local_network_failed(error):
            result = "The local network could not reach the ONVIF service."
        elif isinstance(error, ModuleNotFoundError):
            result = "ONVIF dependencies are missing."
        else:
            result = f"Could not check the ONVIF service on port 80 ({safe_failure_detail(error)})."
    else:
        result = (
            "ONVIF movement controls are available." if capabilities
            else "The camera reported no supported ONVIF movement controls."
        )
    if not stop_signal().is_set():
        send("ptzStatus", message=f"PTZ: {result}")


def ezviz_stream_error(error):
    if authorization_failed(error):
        return "Camera login failed. Check the local EZVIZ camera username and password."
    return "Could not play the EZVIZ stream. Check that RTSP is enabled on the camera."


def live_stream_url(request):
    user = quote(request["username"], safe="")
    password = quote(request["password"], safe="")
    host = request["host"]
    if ":" in host and not host.startswith("["):
        host = f"[{host}]"
    high_quality = request.get("quality", "high") == "high"
    if request.get("cameraKind") == "onvif":
        uri = urlsplit(onvif_stream_uri(request, high_quality))
        if uri.scheme not in {"rtsp", "rtsps"} or not uri.hostname:
            raise ValueError("Invalid ONVIF stream address")
        # Use the configured host even if the camera advertises another hostname.
        authority = f"{user}:{password}@{host}"
        if uri.port is not None:
            authority += f":{uri.port}"
        url = urlunsplit((uri.scheme, authority, uri.path, uri.query, ""))
    elif request.get("cameraKind") == "ezviz":
        channel = "101" if high_quality else "102"
        port = request.get("port", 554)
        url = f"rtsp://{user}:{password}@{host}:{port}/Streaming/Channels/{channel}"
    else:
        if request.get("dualLens") is True and request.get("lens") == "telephoto":
            stream_name = "stream6" if high_quality else "stream7"
        else:
            stream_name = "stream1" if high_quality else "stream2"
        url = f"rtsp://{user}:{password}@{host}:554/{stream_name}"
    return url


def live_view(request, test=False):
    import av
    high_quality = request.get("quality", "high") == "high"
    url = live_stream_url(request)
    with av.open(url, options={"rtsp_transport": "tcp"}, timeout=(6, 8)) as input_stream:
        stream = input_stream.streams.video[0]
        encoder = None
        previous = 0
        for frame in input_stream.decode(stream):
            if stop_signal().is_set():
                break
            if test:
                send("status", message=f"Live stream connected · {frame.width} × {frame.height}")
                return True
            now = time.monotonic()
            if now - previous < 0.08:
                continue
            previous = now
            if encoder is None:
                encoder = av.CodecContext.create("mjpeg", "w")
                width = frame.width if high_quality else min(640, frame.width)
                encoder.width = width // 2 * 2
                encoder.height = max(2, round(encoder.width * frame.height / frame.width / 2) * 2)
                encoder.pix_fmt = "yuvj420p"
                encoder.open()
                send("format", message=f"{encoder.width} × {encoder.height}")
            frame = frame.reformat(width=encoder.width, height=encoder.height, format=encoder.pix_fmt)
            frame.pts = None
            for packet in encoder.encode(frame):
                send("frame", frame=base64.b64encode(bytes(packet)).decode("ascii"))
        if test and not stop_signal().is_set():
            send("error", message="The camera opened the stream but did not return video.")


async def discover_cameras():
    from kasa import Discover
    from onvif import ONVIFDiscovery

    cameras = {}

    def found(packet):
        info = packet.get("discovery_response", {})
        data = info.get("result", info)
        if not isinstance(data, dict) or "IPCAMERA" not in str(data.get("device_type", "")).upper():
            return
        try:
            address = IPv4Address(packet["meta"]["ip"])
        except (ValueError, KeyError):
            return
        if address in cameras:
            return
        model = re.sub(r"[^A-Za-z0-9 ()_.-]", "", str(data.get("device_model") or ""))[:40].strip()
        name = f"Tapo {model}" if model and not model.lower().startswith("tapo") else model
        cameras[address] = name or "Tapo Camera"
        features = {"dualLens": True} if re.search(r"\bC575D\b", model, re.I) else {}
        send("camera", host=str(address), port=2020, name=cameras[address], cameraKind="tapo", **features)

    tapo, onvif = await asyncio.gather(
        Discover.discover(discovery_timeout=5, on_discovered_raw=found),
        asyncio.to_thread(ONVIFDiscovery(timeout=4).discover),
        return_exceptions=True,
    )
    for device in onvif if isinstance(onvif, list) else []:
        if stop_signal().is_set():
            return
        try:
            address = IPv4Address(device["host"])
            port = int(device["port"])
        except (KeyError, TypeError, ValueError):
            continue
        if device.get("use_https") or not 1 <= port <= 65535 or (address in cameras and port == 2020):
            continue
        endpoint = (address, port)
        if endpoint in cameras:
            continue
        scopes = device.get("scopes", [])
        scopes_and_types = " ".join(scopes + device.get("types", []) + device.get("services", [])).lower()
        if not any(item in scopes_and_types for item in ("networkvideotransmitter", "/type/video_encoder", "media")):
            continue
        name = next((unquote(scope.split("/name/", 1)[1]) for scope in scopes if "/name/" in scope), "")
        name = "".join(character for character in name if character.isprintable())[:60].strip()
        cameras[endpoint] = name or "ONVIF Camera"
        send("camera", host=str(address), port=port, name=cameras[endpoint], cameraKind="onvif")
    if isinstance(tapo, Exception) and isinstance(onvif, Exception):
        raise tapo
    if not stop_signal().is_set():
        send("discoveryComplete")


def main():
    request = json.loads(sys.stdin.buffer.readline())
    action = request["action"]
    if action != "ptz":
        threading.Thread(target=wait_for_close, daemon=True).start()
    sys.stdout = open(os.devnull, "w")
    try:
        if action == "test" and request.get("cameraKind") == "ezviz":
            test_ezviz_connection(request)
        elif action in {"watch", "test"}:
            watch(request, test=action == "test")
        elif action == "clip":
            download_clip(request)
        elif action == "live":
            live_view(request)
        elif action == "ptz":
            onvif_ptz(request)
        elif action == "discover":
            asyncio.run(discover_cameras())
    except ModuleNotFoundError:
        send("error", message="Camera helper dependencies are missing. Run the setup script.")
    except Exception as error:
        if not stop_signal().is_set():
            unauthorized = "401" in str(error) or "unauthorized" in str(error).lower()
            if action == "clip":
                message = (
                    "Playback authorization failed. Check the separate TP-Link sign-in password."
                    if unauthorized else "Could not retrieve this camera’s SD-card recording."
                )
            elif request.get("cameraKind") == "ezviz" and action in {"live", "test"}:
                message = ezviz_stream_error(error)
            elif action == "live":
                message = "Could not open the live stream. Check the Camera Account and camera connection."
            elif action == "discover":
                message = "Could not scan the network. Check your Wi-Fi and Local Network permission."
            else:
                message = "Could not start the camera connection."
            send("error", message=message)


if __name__ == "__main__":
    main()
