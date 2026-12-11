"""Run the shared camera operations with a separate cancellation token per Android task."""

import asyncio
import json
import time

import camera_bridge as bridge

# Start these imports before the app opens any connections so dependency issues
# can be reported once, and Android can extract the bundled ONVIF WSDL files.
def initialize():
    import kasa
    import onvif
    import pytapo
    import pytapo.media_stream.downloader


class Cancellation:
    def __init__(self, flag):
        self.flag = flag

    def is_set(self):
        return self.flag.get()

    def wait(self, seconds):
        end = time.monotonic() + seconds
        while not self.is_set():
            remaining = end - time.monotonic()
            if remaining <= 0:
                return False
            time.sleep(min(0.1, remaining))
        return True


def run(action, config, flag, callback):
    request = json.loads(config)
    cancellation = Cancellation(flag)
    token = bridge.WORKER.set((cancellation, callback.report))
    try:
        if cancellation.is_set():
            return
        if action == "watch":
            bridge.watch(request)
        elif action == "test":
            bridge.watch(request, test=True)
        elif action == "discover":
            asyncio.run(bridge.discover_cameras())
        elif action == "stream":
            bridge.send("stream", url=bridge.live_stream_url(request))
        elif action == "ptzCapabilities":
            capabilities = bridge.find_onvif_ptz(request)
            if capabilities is None and request.get("dualLens"):
                bridge.send("ptzStatus", message="The camera reported no ONVIF movement controls.")
            return capabilities
        elif action == "clip":
            from android_recording import RecordingBusy, download_recording

            try:
                bridge.download_clip(request, transfer=download_recording)
            except RecordingBusy:
                bridge.send("error", message="The camera is busy with another stream. Close it and try again.")
    except Exception as error:
        if cancellation.is_set():
            return
        if bridge.authorization_failed(error):
            message = "Camera login failed. Check the camera account."
        elif bridge.local_network_failed(error):
            message = "Could not reach the camera. Check your Wi-Fi connection."
        else:
            message = {
                "discover": "Could not scan for cameras.",
                "stream": "Could not get the live stream.",
                "clip": "Could not open the SD-card recording.",
                "ptzCapabilities": "Could not check camera movement controls.",
            }.get(action, "The camera did not complete the request.")
        bridge.send("error", message=message)
    finally:
        bridge.WORKER.reset(token)


def directions(capabilities):
    return json.dumps(list(capabilities[3]))


def move(capabilities, direction):
    bridge.perform_ptz_move(capabilities, direction)
