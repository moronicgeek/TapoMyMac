import asyncio
import base64
from contextlib import nullcontext
from io import BytesIO
from pathlib import Path
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

from lxml import etree
from onvif import ONVIFOperationException
from zeep.exceptions import Fault

from Support import camera_bridge as bridge


class CameraBridgeTests(unittest.TestCase):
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
            bridge.emit_events(reply, parser)
        send.assert_called_once_with(
            "event", detection="person", active=True, timestamp=1795982400, clockOffset=0
        )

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
