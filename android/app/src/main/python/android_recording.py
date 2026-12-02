"""Read and save the Tapo camera's MPEG-TS stream for VLC playback on Android."""

import asyncio
from contextlib import aclosing
import json

from pytapo.media_stream._utils import StreamType
from pytapo.media_stream.downloader import Downloader

import camera_bridge as bridge


class RecordingBusy(Exception):
    pass


class VideoClock:
    # Tapo's realtime playback fallback may continue past the requested clip.
    # Video presentation timestamps let us stop at its end without FFprobe.
    PACKET_SIZE = 188
    WRAP = 1 << 33
    TICKS_PER_SECOND = 90_000

    def __init__(self):
        self.remainder = b""
        self.pid = None
        self.first = None
        self.seconds = 0.0

    def read(self, data):
        data = self.remainder + data
        offset = 0
        while len(data) - offset >= self.PACKET_SIZE:
            if data[offset] != 0x47:
                offset += 1
                continue
            packet = data[offset:offset + self.PACKET_SIZE]
            offset += self.PACKET_SIZE
            if not packet[1] & 0x40:
                continue
            pid = ((packet[1] & 0x1F) << 8) | packet[2]
            if self.pid is not None and pid != self.pid:
                continue
            control = packet[3] & 0x30
            if control not in (0x10, 0x30):
                continue
            start = 5 + packet[4] if control == 0x30 else 4
            pes = packet[start:start + 14]
            if (len(pes) < 14 or pes[:3] != b"\0\0\x01" or not 0xE0 <= pes[3] <= 0xEF
                    or not pes[7] & 0x80 or pes[8] < 5):
                continue
            pts = ((pes[9] & 0x0E) << 29) | (pes[10] << 22) | ((pes[11] & 0xFE) << 14)
            pts |= (pes[12] << 7) | (pes[13] >> 1)
            if self.first is None:
                self.pid = pid
                self.first = pts
            elapsed = ((pts - self.first + self.WRAP // 2) % self.WRAP) - self.WRAP // 2
            self.seconds = max(self.seconds, elapsed / self.TICKS_PER_SECOND)
        self.remainder = data[offset:]


async def transfer(camera, start, end, method, target, window):
    # Keep the request shape aligned with the pinned PyTapo downloader, which
    # uses the same media session for fast download and older realtime firmware.
    request = Downloader(camera, start, end, 0, method=method)._buildRequest()
    session = camera.getMediaSession(StreamType.Download)
    session.set_window_size(window)
    clock = VideoClock()
    duration = end - start
    async with session, aclosing(session.transceive(json.dumps(request))) as replies:
        with target.open("wb") as output:
            while not bridge.stop_signal().is_set():
                try:
                    reply = await asyncio.wait_for(anext(replies), timeout=30)
                except (StopAsyncIteration, asyncio.TimeoutError):
                    break
                if reply.mimetype == "video/mp2t":
                    output.write(reply.plaintext)
                    clock.read(reply.plaintext)
                    if clock.seconds >= duration:
                        return "complete"
                elif reply.mimetype == "application/json":
                    try:
                        message = json.loads(reply.plaintext)
                    except (ValueError, UnicodeError):
                        continue
                    if not isinstance(message, dict):
                        continue
                    params = message.get("params") or {}
                    if message.get("type") == "response":
                        code = params.get("error_code")
                        if code in Downloader.BUSY_ERROR_CODES:
                            return "busy"
                        if code not in (0, None) and method == "download":
                            return "unsupported"
                    if (message.get("type") == "notification" and params.get("event_type") == "stream_status"
                            and params.get("status") == "finished" and output.tell() > 0):
                        return "complete"
    if clock.seconds > 0 and clock.seconds >= duration - 5:
        return "short"
    return "incomplete"


async def download_recording(camera, start, end, folder):
    target = folder / "recording.ts"
    part = folder / "recording.part"
    method = "download"
    attempts = 0
    try:
        while attempts < 2 and not bridge.stop_signal().is_set():
            result = await transfer(camera, start, end, method, part, 50)
            if bridge.stop_signal().is_set():
                return []
            if result == "unsupported":
                method = "playback"
                continue
            if result == "busy":
                raise RecordingBusy
            attempts += 1
            if result == "complete" or (result == "short" and attempts == 2):
                part.replace(target)
                return [target]
        return []
    finally:
        part.unlink(missing_ok=True)
