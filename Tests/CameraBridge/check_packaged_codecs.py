"""Verify the installed video stack only links the intended FFmpeg build."""

import ctypes
from pathlib import Path
import subprocess
import sys

import av


app = Path(sys.argv[1])
frameworks = app / "Contents/Frameworks"
executables = app / "Contents/MacOS"
extensions = list(Path(av.__file__).parent.rglob("*.so"))
libraries = [library for library in frameworks.glob("*.dylib") if not library.is_symlink()]
assert extensions and libraries

for binary in [*extensions, *libraries, executables / "ffmpeg", executables / "ffprobe"]:
    links = subprocess.check_output(["/usr/bin/otool", "-L", str(binary)], text=True).splitlines()[1:]
    for line in links:
        dependency = line.strip().split(" (compatibility version ", 1)[0]
        if dependency.startswith(("/usr/lib/", "/System/Library/")):
            continue
        assert dependency.startswith("@rpath/"), f"{binary.name} links an unexpected path: {dependency}"
        assert (frameworks / dependency.removeprefix("@rpath/")).is_file(), (
            f"{binary.name} links a missing packaged library: {dependency}"
        )

codec = ctypes.CDLL(str(frameworks / "libavcodec.dylib"))
codec.avcodec_license.restype = ctypes.c_char_p
assert codec.avcodec_license().startswith(b"LGPL"), codec.avcodec_license()
assert av.ffmpeg_version_info == "8.1.3", av.ffmpeg_version_info
assert not {"libx264", "libx265"} & av.codecs_available
print("Packaged PyAV and FFmpeg use the app's shared LGPL FFmpeg 8.1.3 build")
