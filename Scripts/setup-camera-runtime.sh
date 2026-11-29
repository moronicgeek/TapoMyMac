#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
python3 -m venv .build/camera-venv
.build/camera-venv/bin/python -m pip install -r Support/requirements.txt
