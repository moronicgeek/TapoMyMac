"""Local worker for camera I/O. Reads one request from stdin as JSON."""

import asyncio
import base64
from datetime import datetime, timezone
from ipaddress import IPv4Address
import json
import os
from pathlib import Path
import re
import sys
import threading
import time
from urllib.parse import quote, unquote, urlsplit, urlunsplit

OUTPUT = sys.stdout
STOP = threading.Event()
TOPICS = {
    "RuleEngine/CellMotionDetector/Motion": ("motion", "IsMotion"),
    "RuleEngine/PeopleDetector/People": ("person", "IsPeople"),
    "RuleEngine/CellMotionDetector/People": ("person", "IsPeople"),
    "VideoSource/MotionAlarm": ("motion", "State"),
    "RuleEngine/MotionRegionDetector/Motion": ("motion", "State"),
    "RuleEngine/MyRuleDetector/PeopleDetect": ("person", "State"),
}


def send(kind, **fields):
    print(json.dumps({"kind": kind, **fields}), file=OUTPUT, flush=True)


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


def emit_events(reply, parser, active_sources):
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
            send(
                "event",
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


def watch(request, test=False):
    from onvif import CacheMode, ONVIFClient, ONVIFOperationException, ONVIFParser
    from zeep.exceptions import Fault

    backoff = 1
    explicit_lease = True
    while not STOP.is_set():
        manager = None
        connected = False
        stage = "connect to the ONVIF device"
        try:
            parser = ONVIFParser(extract_xpaths={
                "topic": ".//{http://docs.oasis-open.org/wsn/b-2}Topic"
            })
            camera = ONVIFClient(
                request["host"], request["port"], request["username"],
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
            manager, pullpoint = subscription_clients(camera, reference, request["host"], request["port"])
            deadline = lease_deadline(reference)
            active_sources = {}
            while not STOP.is_set():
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
                if not connected:
                    send("status", message="Connected")
                    connected = True
                    backoff = 1
                if test or STOP.is_set():
                    return
                emit_events(reply, parser, active_sources)
                STOP.wait(max(0, 0.25 - (time.monotonic() - before)))
        except Exception as error:
            if STOP.is_set():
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
                send("error", message=message)
                return
            send("status", message=f"Reconnecting · {message}")
        finally:
            if manager is not None:
                try:
                    manager.Unsubscribe()
                except Exception:
                    pass
        STOP.wait(backoff)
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
        if STOP.is_set():
            return


def download_clip(request):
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
    while not STOP.is_set():
        interval = matching_interval(find_recordings(camera, event), event)
        if interval is not None and interval[1] < time.time() - correction - Downloader.FRESH_RECORDING_TIME_SECONDS:
            break
        if time.monotonic() >= deadline:
            send("error", message="No finished SD-card recording matches this alert.")
            return
        send("status", message="Waiting for recording…")
        STOP.wait(4)
    if STOP.is_set():
        return
    folder = Path(request["output"])
    downloader = Downloader(
        camera, *interval, correction, str(folder), padding=0,
        overwriteFiles=False, window_size=50, fileName="recording.mp4", stall_timeout=30,
    )
    send("status", message="Downloading recording…")
    asyncio.run(transfer_recording(downloader))
    if STOP.is_set():
        return
    clips = list(folder.glob("*.mp4"))
    if len(clips) != 1 or clips[0].stat().st_size == 0:
        send("error", message="The camera did not return a playable clip.")
    else:
        send("clip", message=clips[0].name)


def onvif_stream_uri(request, high_quality):
    from onvif import CacheMode, ONVIFClient, ONVIFOperationException

    camera = ONVIFClient(request["host"], request["port"], request["username"],
                         request["password"], timeout=8, cache=CacheMode.MEM)
    for media2 in (False, True):
        try:
            if media2:
                service = camera.media2()
                profiles = service.GetProfiles(Type=["VideoSource", "VideoEncoder"])
            else:
                service = camera.media()
                profiles = service.GetProfiles()
            video = []
            for profile in profiles or []:
                if media2:
                    config = getattr(profile, "Configurations", None)
                    encoder = getattr(config, "VideoEncoder", None)
                    source = getattr(config, "VideoSource", None)
                else:
                    encoder = getattr(profile, "VideoEncoderConfiguration", None)
                    source = getattr(profile, "VideoSourceConfiguration", None)
                resolution = getattr(encoder, "Resolution", None)
                if getattr(profile, "token", None) and resolution:
                    video.append((resolution.Width * resolution.Height,
                                  getattr(source, "SourceToken", None), profile.token))
            if not video:
                continue
            # Keep quality changes on the same video source on multi-channel devices.
            first_source = video[0][1]
            candidates = [item for item in video if item[1] == first_source]
            select = max if high_quality else min
            token = select(candidates, key=lambda item: item[0])[2]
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


def live_view(request):
    import av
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
    else:
        stream_name = "stream1" if high_quality else "stream2"
        url = f"rtsp://{user}:{password}@{host}:554/{stream_name}"
    with av.open(url, options={"rtsp_transport": "tcp"}, timeout=(6, 8)) as input_stream:
        stream = input_stream.streams.video[0]
        encoder = None
        previous = 0
        for frame in input_stream.decode(stream):
            if STOP.is_set():
                break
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
        send("camera", host=str(address), port=2020, name=cameras[address], cameraKind="tapo")

    tapo, onvif = await asyncio.gather(
        Discover.discover(discovery_timeout=5, on_discovered_raw=found),
        asyncio.to_thread(ONVIFDiscovery(timeout=4).discover),
        return_exceptions=True,
    )
    for device in onvif if isinstance(onvif, list) else []:
        if STOP.is_set():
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
    if not STOP.is_set():
        send("discoveryComplete")


def main():
    request = json.loads(sys.stdin.buffer.readline())
    threading.Thread(target=wait_for_close, daemon=True).start()
    sys.stdout = open(os.devnull, "w")
    action = request["action"]
    try:
        if action in {"watch", "test"}:
            watch(request, test=action == "test")
        elif action == "clip":
            download_clip(request)
        elif action == "live":
            live_view(request)
        elif action == "discover":
            asyncio.run(discover_cameras())
    except ModuleNotFoundError:
        send("error", message="Camera helper dependencies are missing. Run the setup script.")
    except Exception as error:
        if not STOP.is_set():
            unauthorized = "401" in str(error) or "unauthorized" in str(error).lower()
            if action == "clip":
                message = (
                    "Playback authorization failed. Check the separate TP-Link sign-in password."
                    if unauthorized else "Could not retrieve this camera’s SD-card recording."
                )
            elif action == "live":
                message = "Could not open the live stream. Check the Camera Account and camera connection."
            elif action == "discover":
                message = "Could not scan the network. Check your Wi-Fi and Local Network permission."
            else:
                message = "Could not start the camera connection."
            send("error", message=message)


if __name__ == "__main__":
    main()
