import asyncio
import base64
from contextlib import nullcontext
from datetime import timedelta
from io import BytesIO
from pathlib import Path
import tempfile
from threading import Event
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

from lxml import etree
from onvif import ONVIFOperationException
from zeep.exceptions import Fault

from Support import camera_bridge as bridge


class CameraBridgeTests(unittest.TestCase):
    def test_dual_lens_streams_use_lens_and_quality_independently(self):
        request = {"host": "192.0.2.1", "port": 2020, "username": "a@b", "password": "x:y",
                   "cameraKind": "tapo", "dualLens": True}
        for lens, quality, stream in [("wide", "high", 1), ("wide", "standard", 2),
                                      ("telephoto", "high", 6), ("telephoto", "standard", 7)]:
            with self.subTest(lens=lens, quality=quality):
                url = bridge.live_stream_url({**request, "lens": lens, "quality": quality})
                self.assertEqual(url, f"rtsp://a%40b:x%3Ay@192.0.2.1:554/stream{stream}")
        url = bridge.live_stream_url({**request, "dualLens": False, "lens": "telephoto"})
        self.assertTrue(url.endswith("/stream1"))

    def test_ezviz_uses_the_selected_rtsp_port_and_quality(self):
        import av

        frame = av.VideoFrame(512, 288, "yuv420p")
        stream = SimpleNamespace(streams=SimpleNamespace(video=[None]), decode=lambda _: iter([frame]))
        request = {
            "host": "192.0.2.1", "port": 8554, "username": "admin",
            "password": "fixture", "cameraKind": "ezviz",
        }
        for quality, channel in [("high", "101"), ("standard", "102")]:
            with self.subTest(quality=quality), patch("av.open", return_value=nullcontext(stream)) as opened, \
                 patch.object(bridge, "send") as send:
                bridge.live_view({**request, "quality": quality}, test=True)
            self.assertEqual(opened.call_args.args[0], f"rtsp://admin:fixture@192.0.2.1:8554/Streaming/Channels/{channel}")
            send.assert_called_once_with("status", message="Live stream connected · 512 × 288")

    def test_onvif_quality_uses_the_camera_profiles_for_the_same_source(self):
        def profile(token, width, height, source):
            return SimpleNamespace(
                token=token,
                VideoSourceConfiguration=SimpleNamespace(SourceToken=source),
                VideoEncoderConfiguration=SimpleNamespace(Resolution=SimpleNamespace(Width=width, Height=height)),
            )

        camera = Mock()
        service = camera.media.return_value
        service.GetProfiles.return_value = [
            profile("standard", 640, 360, "first"),
            profile("other-channel", 3840, 2160, "second"),
            profile("high", 1920, 1080, "first"),
        ]
        service.GetStreamUri.return_value = SimpleNamespace(Uri="rtsp://camera/Streaming/Channels/101")
        request = {"host": "127.0.0.1", "port": 80, "username": "fixture", "password": "fixture"}
        with patch("onvif.ONVIFClient", return_value=camera):
            for high, token in [(True, "high"), (False, "standard")]:
                self.assertEqual(bridge.onvif_stream_uri(request, high), service.GetStreamUri.return_value.Uri)
                self.assertEqual(service.GetStreamUri.call_args.kwargs["ProfileToken"], token)
        camera.media2.assert_not_called()

    def test_onvif_media2_fallback_and_rtsp_endpoint(self):
        camera = Mock()
        camera.media.return_value.GetProfiles.return_value = []
        media2 = camera.media2.return_value
        media2.GetProfiles.return_value = [
            SimpleNamespace(token="video", Configurations=SimpleNamespace(
                VideoSource=SimpleNamespace(SourceToken="source"),
                VideoEncoder=SimpleNamespace(Resolution=SimpleNamespace(Width=1280, Height=720)),
            )),
        ]
        media2.GetStreamUri.return_value = "rtsp://advertised:8554/live?channel=1"
        request = {
            "host": "127.0.0.1", "port": 80, "username": "a@b", "password": "x:y", "cameraKind": "onvif",
        }
        stream = SimpleNamespace(streams=SimpleNamespace(video=[None]), decode=lambda _: iter(()))
        with patch("onvif.ONVIFClient", return_value=camera), \
             patch("av.open", return_value=nullcontext(stream)) as playback:
            bridge.live_view(request)
        media2.GetStreamUri.assert_called_once_with(Protocol="RTSP", ProfileToken="video")
        self.assertEqual(playback.call_args.args[0], "rtsp://a%40b:x%3Ay@127.0.0.1:8554/live?channel=1")

    def test_ezviz_ptz_uses_onvif_port_and_advertises_pan_tilt(self):
        request = {
            "host": "192.0.2.1", "port": 8554, "username": "admin",
            "password": "fixture", "cameraKind": "ezviz",
        }
        camera = Mock()
        camera.media.return_value.GetProfiles.return_value = [SimpleNamespace(
            token="video",
            VideoEncoderConfiguration=SimpleNamespace(Resolution=SimpleNamespace(Width=640, Height=360)),
            PTZConfiguration=SimpleNamespace(token="ptz"),
        )]
        bounds = SimpleNamespace(Min=-1, Max=1)
        space = SimpleNamespace(URI="TranslationGenericSpace", XRange=bounds, YRange=bounds)
        camera.ptz.return_value.GetConfigurationOptions.return_value = SimpleNamespace(
            Spaces=SimpleNamespace(RelativePanTiltTranslationSpace=[space]),
        )

        def connect(host, port, username, password, **options):
            if port != 80:
                raise ConnectionRefusedError
            return camera

        with patch("onvif.ONVIFClient", side_effect=connect), patch.object(bridge, "send") as send, \
             patch.object(bridge.sys, "stdin", SimpleNamespace(buffer=BytesIO())):
            bridge.onvif_ptz(request)
        send.assert_called_once_with("ptzCapabilities", ptzDirections=["left", "up", "down", "right"])

    def test_ezviz_connection_reports_ptz_failures_separately_from_video(self):
        request = {"cameraKind": "ezviz"}
        for outcome, expected in [
            (ConnectionRefusedError("Connection refused"), "PTZ: The camera refused the ONVIF connection on port 80."),
            (ONVIFOperationException("GetProfiles", Fault("NotAuthorized")), "PTZ: ONVIF rejected the camera account."),
            (None, "PTZ: The camera reported no supported ONVIF movement controls."),
        ]:
            with self.subTest(outcome=outcome), patch.object(bridge, "live_view", return_value=True) as live, \
                 patch.object(bridge, "watch") as watch, \
                 patch.object(bridge, "find_onvif_ptz", side_effect=[outcome]) as probe, \
                 patch.object(bridge, "send") as send:
                bridge.test_ezviz_connection(request)
            live.assert_called_once_with(request, test=True)
            watch.assert_called_once_with(request, test=True)
            probe.assert_called_once_with(request)
            send.assert_called_once_with("ptzStatus", message=expected)

    def test_ezviz_still_tests_alerts_when_rtsp_fails(self):
        request = {"cameraKind": "ezviz"}
        with patch.object(bridge, "live_view", side_effect=ConnectionRefusedError), \
             patch.object(bridge, "watch") as watch, patch.object(bridge, "find_onvif_ptz") as ptz, \
             patch.object(bridge, "send") as send:
            bridge.test_ezviz_connection(request)
        watch.assert_called_once_with(request, test=True)
        ptz.assert_not_called()
        send.assert_called_once_with(
            "error", message="Could not play the EZVIZ stream. Check that RTSP is enabled on the camera."
        )

    def test_ptz_only_controls_the_stream_source_and_advertised_directions(self):
        def profile(token, source, config=None):
            return SimpleNamespace(
                token=token,
                VideoSourceConfiguration=SimpleNamespace(SourceToken=source),
                VideoEncoderConfiguration=SimpleNamespace(Resolution=SimpleNamespace(Width=640, Height=360)),
                PTZConfiguration=SimpleNamespace(token=config),
            )

        camera = Mock()
        camera.media.return_value.GetProfiles.return_value = [
            profile("standard", "first"), profile("other", "second", "other-ptz"),
        ]
        request = {"host": "127.0.0.1", "port": 2020, "username": "fixture", "password": "fixture"}
        with patch("onvif.ONVIFClient", return_value=camera), patch.object(bridge, "send") as send:
            bridge.onvif_ptz(request)
        send.assert_not_called()
        camera.ptz.assert_not_called()

        camera.media.return_value.GetProfiles.return_value.append(profile("high", "first", "first-ptz"))
        ptz = camera.ptz.return_value
        pan = SimpleNamespace(URI="TranslationGenericSpace",
                              XRange=SimpleNamespace(Min=-1, Max=1), YRange=SimpleNamespace(Min=0, Max=0))
        zoom = SimpleNamespace(URI="VelocityGenericSpace", XRange=SimpleNamespace(Min=-1, Max=1))
        ptz.GetConfigurationOptions.return_value = SimpleNamespace(
            Spaces=SimpleNamespace(RelativePanTiltTranslationSpace=[pan], ContinuousZoomVelocitySpace=[zoom]),
            PTZTimeout=SimpleNamespace(Min=timedelta(seconds=1), Max=timedelta(seconds=10)),
        )
        commands = BytesIO(b'{"direction":"left"}\n{"direction":"up"}\n{"direction":"zoomIn"}\n')
        with patch("onvif.ONVIFClient", return_value=camera), patch.object(bridge, "send") as send, \
             patch.object(bridge.sys, "stdin", SimpleNamespace(buffer=commands)), \
             patch.object(bridge.time, "sleep") as sleep:
            bridge.onvif_ptz(request)
        ptz.GetConfigurationOptions.assert_called_once_with(ConfigurationToken="first-ptz")
        self.assertEqual(send.call_args_list, [
            call("ptzCapabilities", ptzDirections=["left", "right", "zoomOut", "zoomIn"]),
            call("ptzComplete"),
            call("ptzError", message="This movement is unavailable on this camera."),
            call("ptzComplete"),
        ])
        self.assertEqual(ptz.method_calls[1:], [
            call.RelativeMove(ProfileToken="high", Translation={"PanTilt": {"x": -0.1, "y": 0, "space": pan.URI}}),
            call.ContinuousMove(ProfileToken="high", Velocity={"Zoom": {"x": 0.5, "space": zoom.URI}},
                                Timeout=timedelta(seconds=1)),
            call.Stop(ProfileToken="high", PanTilt=False, Zoom=True),
        ])
        sleep.assert_called_once_with(0.35)

        # The C575D has one motorized head, even when the first source is fixed.
        camera.media.return_value.GetProfiles.return_value.pop()
        camera.media.return_value.GetProfiles.return_value[0] = profile("standard", "first", "wide-zoom")
        ptz.GetConfigurationOptions.side_effect = [
            SimpleNamespace(Spaces=SimpleNamespace(ContinuousZoomVelocitySpace=[zoom])),
            ptz.GetConfigurationOptions.return_value,
        ]
        with patch("onvif.ONVIFClient", return_value=camera):
            capabilities = bridge.find_onvif_ptz({**request, "cameraKind": "tapo", "dualLens": True})
            bridge.perform_ptz_move(capabilities, "right")
        ptz.RelativeMove.assert_called_with(ProfileToken="other",
                                            Translation={"PanTilt": {"x": -0.1, "y": 0, "space": pan.URI}})

    def test_c575d_arrow_directions_use_the_reversed_axis_limits(self):
        space = SimpleNamespace(URI="GenericSpace", XRange=SimpleNamespace(Min=-0.5, Max=1),
                                YRange=SimpleNamespace(Min=-1, Max=0.5))
        for kind, operation, fraction in [("RelativePanTiltTranslationSpace", "relative", 0.1),
                                          ("ContinuousPanTiltVelocitySpace", "continuous", 0.5)]:
            options = SimpleNamespace(Spaces=SimpleNamespace(**{kind: [space]}, ContinuousZoomVelocitySpace=[space]))
            moves = bridge.ptz_moves(options, reverse_pan_tilt=True)
            for direction, x, y in [("left", 1, 0), ("right", -0.5, 0), ("up", 0, -1), ("down", 0, 0.5)]:
                with self.subTest(direction=direction, operation=operation):
                    self.assertEqual(moves[direction], (operation, {"PanTilt": {
                        "x": x * fraction, "y": y * fraction, "space": space.URI,
                    }}))
            self.assertEqual(moves["zoomIn"][1]["Zoom"]["x"], 0.5)
            self.assertEqual(moves["zoomOut"][1]["Zoom"]["x"], -0.25)

    def test_network_discovery_merges_tapo_and_onvif_results(self):
        async def tapo_scan(*, discovery_timeout, on_discovered_raw):
            on_discovered_raw({"meta": {"ip": "192.0.2.1"}, "discovery_response": {
                "result": {"device_type": "SMART.IPCAMERA", "device_model": "C320WS"}
            }})
            on_discovered_raw({"meta": {"ip": "192.0.2.4"}, "discovery_response": {
                "result": {"device_type": "SMART.IPCAMERA", "device_model": "C575D(EU)"}
            }})

        detections = [
            {"host": "192.0.2.1", "port": 2020, "types": ["dn:NetworkVideoTransmitter"]},
            {"host": "192.0.2.2", "port": 80, "types": ["dn:NetworkVideoTransmitter"],
             "scopes": ["onvif://www.onvif.org/name/Test%20Camera"]},
            {"host": "192.0.2.3", "port": 80, "types": ["Device"]},
        ]
        with patch("kasa.Discover.discover", side_effect=tapo_scan), \
             patch("onvif.ONVIFDiscovery.discover", return_value=detections), patch.object(bridge, "send") as send:
            asyncio.run(bridge.discover_cameras())
        self.assertEqual(send.call_args_list, [
            call("camera", host="192.0.2.1", port=2020, name="Tapo C320WS", cameraKind="tapo"),
            call("camera", host="192.0.2.4", port=2020, name="Tapo C575D(EU)", cameraKind="tapo", dualLens=True),
            call("camera", host="192.0.2.2", port=80, name="Test Camera", cameraKind="onvif"),
            call("discoveryComplete"),
        ])

    def test_live_quality_selects_the_stream_and_preserves_high_resolution(self):
        import av

        frame = av.VideoFrame(2560, 1440, "yuv420p")
        for plane in frame.planes:
            plane.update(bytes([128]) * plane.buffer_size)
        stream = SimpleNamespace(streams=SimpleNamespace(video=[None]), decode=lambda _: iter([frame]))
        request = {"host": "127.0.0.1", "username": "fixture", "password": "fixture"}

        for options, suffix, dimensions in [
            ({}, "/stream1", (2560, 1440)),
            ({"quality": "standard"}, "/stream2", (640, 360)),
        ]:
            with self.subTest(stream=suffix):
                with patch("av.open", return_value=nullcontext(stream)) as open_stream, \
                     patch.object(bridge, "send") as send:
                    bridge.live_view({**request, **options})
                self.assertTrue(open_stream.call_args.args[0].endswith(suffix))
                send.assert_any_call("format", message=f"{dimensions[0]} × {dimensions[1]}")
                encoded = send.call_args.kwargs["frame"]
                with av.open(BytesIO(base64.b64decode(encoded)), format="mjpeg") as jpeg:
                    actual = next(jpeg.decode(video=0))
                self.assertEqual((actual.width, actual.height), dimensions)

    def test_uses_the_same_camera_endpoint_without_rewriting_its_event_port(self):
        camera = Mock(common_args={"plugins": []})
        endpoint = "http://127.0.0.1:1024/event"
        response = SimpleNamespace(SubscriptionReference=SimpleNamespace(Address=endpoint))
        with patch("onvif.services.events.subscription.Subscription") as manager, \
             patch("onvif.services.events.pullpoint.PullPoint") as pullpoint:
            result = bridge.subscription_clients(camera, response, "127.0.0.1", 2020)
        manager.assert_called_once_with(xaddr=endpoint, plugins=[])
        pullpoint.assert_called_once_with(xaddr=endpoint, plugins=[])
        self.assertEqual(result, (manager.return_value, pullpoint.return_value))
        camera.subscription.assert_not_called()
        camera.pullpoint.assert_not_called()

    def test_ezviz_watcher_receives_motion_on_onvif_port_with_custom_rtsp_port(self):
        request = {
            "host": "192.0.2.1", "port": 8554, "username": "admin",
            "password": "fixture", "cameraKind": "ezviz",
        }
        messages = [
            SimpleNamespace(Message=SimpleNamespace(_value_1=[etree.fromstring(
                f'<Message><Data><SimpleItem Name="IsMotion" Value="{value}"/></Data></Message>'
            )]))
            for value in ("true", "false")
        ]
        response = SimpleNamespace(NotificationMessage=messages)
        camera = Mock()
        pull = camera.pullpoint.return_value.PullMessages
        stop = Event()

        def next_reply(**kwargs):
            if pull.call_count == 1:
                return response
            stop.set()
            return None

        pull.side_effect = next_reply
        with patch("onvif.ONVIFClient", return_value=camera) as connect, \
             patch("onvif.ONVIFParser") as parser, patch.object(bridge, "STOP", stop), \
             patch.object(bridge, "send") as send:
            parser.return_value.get_extracted_texts.return_value = ["tns1:RuleEngine/CellMotionDetector/Motion"] * 2
            bridge.watch(request)

        self.assertEqual(connect.call_args.args, ("192.0.2.1", 80, "admin", "fixture"))
        self.assertEqual(send.call_args_list, [
            call("status", message="Connected"),
            call("event", detection="motion", active=True, timestamp=None, clockOffset=0),
            call("event", detection="motion", active=False, timestamp=None, clockOffset=0),
        ])
        camera.subscription.return_value.Unsubscribe.assert_called_once()

    def test_ezviz_event_check_distinguishes_subscription_success_and_failure(self):
        request = {"host": "192.0.2.1", "port": 554, "username": "admin",
                   "password": "fixture", "cameraKind": "ezviz"}
        camera = Mock()
        for failure, expected in [
            (None, "Alerts: ONVIF subscription connected. Trigger a detection to verify alerts."),
            (ONVIFOperationException("CreatePullPointSubscription", Fault("NotAuthorized")),
             "Alerts: Camera login failed. Check the ONVIF account username and password."),
        ]:
            with self.subTest(failure=failure), patch("onvif.ONVIFClient", return_value=camera), \
                 patch.object(bridge, "send") as send:
                camera.events.return_value.CreatePullPointSubscription.side_effect = failure
                bridge.watch(request, test=True)
            send.assert_called_once_with("eventStatus", message=expected)

    def test_recreates_with_default_lease_when_the_first_pull_is_rejected(self):
        camera = Mock()
        explicit = SimpleNamespace()
        default = SimpleNamespace()
        create = camera.events.return_value.CreatePullPointSubscription
        create.side_effect = [explicit, default]
        camera.pullpoint.return_value.PullMessages.side_effect = [
            ONVIFOperationException("PullMessages", Fault("ResourceUnknown")),
            SimpleNamespace(),
        ]
        with patch("onvif.ONVIFClient", return_value=camera), patch.object(bridge, "send") as send:
            bridge.watch({"host": "127.0.0.1", "port": 2020, "username": "fixture", "password": "fixture"}, test=True)

        self.assertEqual(create.call_args_list, [call(InitialTerminationTime="PT120S"), call()])
        self.assertEqual(camera.pullpoint.call_args_list, [call(explicit), call(default)])
        self.assertEqual(camera.subscription.return_value.Unsubscribe.call_count, 2)
        send.assert_called_once_with("status", message="Connected")

    def test_retries_subscription_without_lease_after_wrapped_camera_fault(self):
        camera = Mock()
        subscription = SimpleNamespace()
        create = camera.events.return_value.CreatePullPointSubscription
        create.side_effect = [
            ONVIFOperationException("CreatePullPointSubscription", Fault("UnacceptableInitialTerminationTime")),
            subscription,
        ]
        with patch("onvif.ONVIFClient", return_value=camera), patch.object(bridge, "send") as send:
            bridge.watch({"host": "127.0.0.1", "port": 2020, "username": "fixture", "password": "fixture"}, test=True)

        self.assertEqual(create.call_args_list, [call(InitialTerminationTime="PT120S"), call()])
        camera.subscription.assert_called_once_with(subscription)
        camera.subscription.return_value.Unsubscribe.assert_called_once()
        send.assert_called_once_with("status", message="Connected")

    def test_initialized_event_preserves_topic_state_and_timestamp(self):
        xml = """<Message xmlns="http://www.onvif.org/ver10/schema"
            PropertyOperation="Initialized" UtcTime="2026-11-29T20:00:00Z">
            <Data><SimpleItem Name="IsPeople" Value="true"/></Data>
            </Message>"""
        reply = SimpleNamespace(NotificationMessage=[
            SimpleNamespace(Message=SimpleNamespace(_value_1=[etree.fromstring(xml)])),
        ])
        parser = SimpleNamespace(get_extracted_texts=lambda *_: ["tns1:RuleEngine/PeopleDetector/People"])
        with patch.object(bridge, "send") as send:
            bridge.emit_events(reply, parser, {})
        send.assert_called_once_with(
            "event", detection="person", active=True, timestamp=1795982400, clockOffset=0
        )

    def test_recognizes_additional_topic_and_field_pairs(self):
        for topic, field, detection in [
            ("tns1:RuleEngine/CellMotionDetector/Motion", "IsMotion", "motion"),
            ("tns1:RuleEngine/CellMotionDetector/People", "IsPeople", "person"),
            ("tns1:VideoSource/MotionAlarm", "State", "motion"),
            ("tns1:RuleEngine/MotionRegionDetector/Motion", "State", "motion"),
            ("tns1:RuleEngine/tnsaxis:VMD3/vmd3_video_2", "active", "motion"),
            ("tns1:RuleEngine/MyRuleDetector/PeopleDetect", "State", "person"),
        ]:
            with self.subTest(topic=topic), patch.object(bridge, "send") as send:
                state = {}
                for value in (" 1 ", "true", "0", "FALSE"):
                    self.emit_detection(state, topic, field, value)
                self.assertEqual(
                    [(msg.kwargs["detection"], msg.kwargs["active"]) for msg in send.call_args_list],
                    [(detection, True), (detection, True), (detection, False), (detection, False)],
                )

    def test_clearing_one_rule_keeps_other_rules_and_topics_active(self):
        region = "tns1:RuleEngine/MotionRegionDetector/Motion"
        alarm = "tns1:VideoSource/MotionAlarm"
        state = {}
        with patch.object(bridge, "send") as send:
            self.emit_detection(state, region, "State", "true", key="first")
            self.emit_detection(state, region, "State", "true", key="second")
            self.emit_detection(state, region, "State", "true", source_token="other", key="first")
            self.emit_detection(state, region, "State", "false", source_token="other", key="first")
            self.emit_detection(state, region, "State", None, key="first", operation="Deleted")
            self.emit_detection(state, alarm, "State", "1")
            self.emit_detection(state, region, "State", "false", key="second")
            self.emit_detection(state, alarm, "State", "0")
        self.assertEqual([msg.kwargs["active"] for msg in send.call_args_list], [True] * 7 + [False])

    def test_dual_lens_people_report_current_source_and_active_lenses(self):
        topic = "tns1:RuleEngine/PeopleDetector/People"
        state = {}
        with patch.object(bridge, "send") as send:
            for token, value in [("1", "true"), ("2", "true"), ("1", "false"), ("2", "false")]:
                self.emit_detection(state, topic, "IsPeople", value, source_token=token, dual_lens=True)
        self.assertEqual([(item.kwargs.get("source"), item.kwargs.get("personSources"), item.kwargs["active"])
                          for item in send.call_args_list],
                         [("1", ["1"], True), ("2", ["1", "2"], True), ("1", ["2"], True), ("2", [], False)])

    def test_ignores_unmapped_topics_fields_and_values(self):
        with patch.object(bridge, "send") as send:
            for topic, field, value in [
                ("tns1:RuleEngine/MyRuleDetector/VehicleDetect", "State", "true"),
                ("tns1:RuleEngine/MyRuleDetector/PeopleDetect", "IsPeople", "true"),
                ("tns1:VideoSource/MotionAlarm", "State", "unknown"),
            ]:
                self.emit_detection({}, topic, field, value)
        send.assert_not_called()

    def emit_detection(self, state, topic, field, value, *, source_token="fixture", key=None, operation="Initialized", dual_lens=False):
        namespace = "{http://www.onvif.org/ver10/schema}"
        message = etree.Element(namespace + "Message", PropertyOperation=operation)
        source = etree.SubElement(message, namespace + "Source")
        etree.SubElement(source, namespace + "SimpleItem", Name="VideoSource", Value=source_token)
        if key is not None:
            keys = etree.SubElement(message, namespace + "Key")
            etree.SubElement(keys, namespace + "SimpleItem", Name="Rule", Value=key)
        if value is not None:
            data = etree.SubElement(message, namespace + "Data")
            etree.SubElement(data, namespace + "SimpleItem", Name=field, Value=value)
        notice = SimpleNamespace(Message=SimpleNamespace(_value_1=[message]))
        reply = SimpleNamespace(NotificationMessage=[notice])
        parser = SimpleNamespace(get_extracted_texts=lambda *_: [topic])
        bridge.emit_events(reply, parser, state, dual_lens=dual_lens)

    def test_clip_match_requires_unique_interval_containing_event(self):
        recordings = [
            {"0": {"startTime": "100", "endTime": "200"}},
            {"1": {"startTime": "300", "endTime": "400"}},
        ]
        self.assertEqual(bridge.matching_interval(recordings, 120), (100, 200))
        self.assertIsNone(bridge.matching_interval(recordings, 200))
        self.assertIsNone(bridge.matching_interval(recordings, 450))
        recordings.append({"2": {"start_time": 110, "end_time": 190}})
        self.assertIsNone(bridge.matching_interval(recordings, 120))

    def test_download_requests_the_matching_interval_and_names_the_mp4(self):
        now = int(time.time())
        matched = (now - 240, now - 180)
        calls = []

        def check_control_thread():
            with self.assertRaises(RuntimeError):
                asyncio.get_running_loop()

        class Camera:
            def getTimeCorrection(self):
                check_control_thread()
                return 0

            def getRecordingsUTC(self, *_):
                check_control_thread()
                return [
                    {"0": {"startTime": matched[0], "endTime": matched[1]}},
                    {"1": {"startTime": now - 150, "endTime": now - 90}},
                ]

        class Downloader:
            FRESH_RECORDING_TIME_SECONDS = 60

            def __init__(self, camera, start, end, correction, directory, *, fileName, **_):
                calls.append((start, end))
                self.output = Path(directory) / fileName

            async def download(self):
                self.output.write_bytes(b"mock recording")
                yield {}

        with tempfile.TemporaryDirectory() as folder:
            request = {
                "host": "127.0.0.1", "username": "fixture", "password": "fixture",
                "playbackPassword": "", "eventTime": now - 200, "output": folder,
            }
            def connect(*_, **__):
                check_control_thread()
                return Camera()

            with patch("pytapo.Tapo", side_effect=connect), \
                 patch("pytapo.media_stream.downloader.Downloader", Downloader), \
                 patch.object(bridge, "send") as send:
                bridge.download_clip(request)
            self.assertEqual(calls, [matched])
            send.assert_any_call("clip", message="recording.mp4")
