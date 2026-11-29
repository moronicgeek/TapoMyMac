"""Exercise PyTapo's FFmpeg commands against a generated recording."""

import asyncio
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import av
from pytapo.media_stream.convert import Convert
from rtp import PayloadType


async def verify_playback(folder):
    transport_stream = folder / "video.ts"
    with av.open(str(transport_stream), "w", format="mpegts") as video:
        stream = video.add_stream("libx264", rate=8)
        stream.width = 64
        stream.height = 48
        stream.pix_fmt = "yuv420p"
        for _ in range(16):
            frame = av.VideoFrame(64, 48, "yuv420p")
            for plane in frame.planes:
                plane.update(bytes([128]) * plane.buffer_size)
            video.mux(stream.encode(frame))
        video.mux(stream.encode())

    for payload, rate, silence in ((PayloadType.PCMA, 8000, 0xD5), (PayloadType.PCMU, 16000, 0xFF)):
        clip = folder / "recording.mp4"
        converter = Convert()
        converter.write(transport_stream.read_bytes(), bytes([silence]) * rate * 2, payload, rate)
        duration = await converter.getLengthAsync(exact=True)
        assert duration and 1.5 <= duration <= 2.5, f"Unexpected recording duration: {duration}"
        await converter.save(str(clip), duration)
        probe = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "stream=codec_type,codec_name", "-of", "json", str(clip)],
            check=True, capture_output=True, text=True,
        )
        codecs = {(entry["codec_type"], entry["codec_name"]) for entry in json.loads(probe.stdout)["streams"]}
        assert codecs == {("video", "h264"), ("audio", "aac")}, f"Unexpected codecs: {codecs}"


if __name__ == "__main__":
    executable_dir = Path(sys.argv[1])
    for tool in ("ffmpeg", "ffprobe"):
        assert shutil.which(tool) == str(executable_dir / tool), f"{tool} resolved outside the app bundle"
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(verify_playback(Path(scratch)))
    print("Packaged FFmpeg verified with H.264 and both G.711 variants")
