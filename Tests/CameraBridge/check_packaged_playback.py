"""Exercise PyTapo's FFmpeg commands against a generated recording."""

import asyncio
import base64
import gzip
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from pytapo.media_stream.convert import Convert
from rtp import PayloadType


async def verify_playback(folder):
    recording = synthetic_video()
    for payload, rate, silence in ((PayloadType.PCMA, 8000, 0xD5), (PayloadType.PCMU, 16000, 0xFF)):
        clip = folder / "recording.mp4"
        converter = Convert()
        converter.write(recording, bytes([silence]) * rate * 2, payload, rate)
        duration = await converter.getLengthAsync(exact=True)
        assert duration and 1.5 <= duration <= 2.5, f"Unexpected recording duration: {duration}"
        await converter.save(str(clip), duration)
        probe = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "stream=codec_type,codec_name", "-of", "json", str(clip)],
            check=True, capture_output=True, text=True,
        )
        codecs = {(entry["codec_type"], entry["codec_name"]) for entry in json.loads(probe.stdout)["streams"]}
        assert codecs == {("video", "h264"), ("audio", "aac")}, f"Unexpected codecs: {codecs}"


def synthetic_video():
    # Sixteen uniform 64x48 YUV420P frames at 8 fps, encoded as H.264 MPEG-TS.
    fixture = Path(__file__).with_name("synthetic-h264.ts.gz.b64")
    return gzip.decompress(base64.b64decode(fixture.read_text()))


if __name__ == "__main__":
    executable_dir = Path(sys.argv[1])
    for tool in ("ffmpeg", "ffprobe"):
        assert shutil.which(tool) == str(executable_dir / tool), f"{tool} resolved outside the app bundle"
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(verify_playback(Path(scratch)))
    print("Packaged FFmpeg verified with H.264 and both G.711 variants")
