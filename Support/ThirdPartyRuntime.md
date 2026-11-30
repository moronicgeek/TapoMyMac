# Third-party runtime materials

- `FFmpeg` contains the exact source archive and build configuration for the shared libraries and the command-line tools. PyAV uses these shared libraries. This build enables LGPL components and omits GPL and nonfree options.
- `PyAV` contains the exact source archive and license for the PyAV bindings.
- `Python` contains provenance, build metadata, and the license texts supplied for the exact Python Build Standalone archive and its native components.
- `Python-Packages.tsv` lists the Python distributions and their notices as supplied in this app's `CameraRuntime/lib/python3.13/site-packages`. The table describes package declarations. It does not assign licenses to combined distributions or to native code incorporated in upstream wheels.

## Public releases

Tapo My Mac is licensed under GPLv3 and uses python-kasa under GPL-3.0-or-later. Get the matching `-source.tar.gz` archive from the same [GitHub release](https://github.com/moronicgeek/TapoMyMac/releases) as your installer. It includes the project checkout and build scripts, FFmpeg and PyAV sources, the installed Python package sources, and the CPython sources and native dependencies identified by the Python Build Standalone recipe. It also includes the separate native library sources used by the cryptography and lxml wheels.

The standalone Python build recipe, `PYTHON.json`, and the installed package inventory identify the upstream components and their sources. The bundled lxml wheel includes its native dependency notices in its license files. To build your own copy, extract the source archive, open `TapoMyMac`, and follow the local build or release packaging instructions in its README. Modified builds can use ad-hoc signing.
