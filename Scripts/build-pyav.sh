#!/bin/bash
set -euo pipefail

python="${1:?Pass the release Python interpreter}"
ffmpeg_prefix="${2:?Pass the shared FFmpeg build}"
wheel_dir="${3:?Pass the destination for the built wheel}"
source_dir="${4:?Pass the destination for the source and license notices}"
archive=av-17.1.0.tar.gz
checksum=7f1e71ff621b66253333926f948e00faae11d855b2442133c65128bca64cdeb3
source_url="https://files.pythonhosted.org/packages/5e/e3/477fa20578c284abeda08d91b63ee9abaebc93445d8feeb989d3d444bae1/$archive"
cache="${TAPO_PYAV_CACHE_DIR:-$PWD/.build/pyav-cache}"
mkdir -p "$wheel_dir" "$source_dir" "$cache"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [[ ! -f "$cache/$archive" ]]; then
    curl --fail --location --retry 3 --output "$tmp/$archive" "$source_url"
    (cd "$tmp" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -)
    mv "$tmp/$archive" "$cache/$archive"
fi
(cd "$cache" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -)
tar -xf "$cache/$archive" -C "$tmp"
MACOSX_DEPLOYMENT_TARGET=14.0 PKG_CONFIG_LIBDIR="$ffmpeg_prefix/lib/pkgconfig" PKG_CONFIG_PATH= \
    uv build --python "$python" --wheel --out-dir "$wheel_dir" "$tmp/av-17.1.0"

cp "$cache/$archive" "$tmp/av-17.1.0/LICENSE.txt" "$source_dir/"
{
    printf 'Source: %s\nSHA-256: %s\n' "$source_url" "$checksum"
    printf 'Built against the shared FFmpeg in the adjacent FFmpeg directory.\n'
} > "$source_dir/BUILD.txt"
