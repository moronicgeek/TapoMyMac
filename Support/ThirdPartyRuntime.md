# Third-party runtime materials

- `FFmpeg` contains the exact source archive and build configuration for the shared libraries and the command-line tools. PyAV uses these shared libraries. This build enables LGPL components and omits GPL and nonfree options.
- `PyAV` contains the exact source archive and license for the PyAV bindings.
- `Python` contains provenance, build metadata, and the license texts supplied for the exact Python Build Standalone archive and its native components.
- `Python-Packages.tsv` lists the Python distributions and their notices as supplied in this app's `CameraRuntime/lib/python3.13/site-packages`. The table describes package declarations. It does not assign licenses to combined distributions or to native code incorporated in upstream wheels.

## Public release review

Review redistribution terms for the complete app before enabling release uploads. The project's license is an owner decision. The bundled python-kasa 0.13.0 distribution declares GPL-3.0-or-later and is imported by the camera process. The corresponding source and license obligations for the resulting distribution need review, including the project's choice of license or any replacement for that integration.

Use the recorded Python Build Standalone release and `PYTHON.json` to review its exact native dependencies. Review native contents of third-party wheels such as cryptography and lxml separately. Retain any required notices, source offer, or corresponding source for those components. FFmpeg and PyAV source archives in this package cover these builds and do not settle those other obligations.
