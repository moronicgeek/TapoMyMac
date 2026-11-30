#!/bin/bash
set -euo pipefail

runtime="${1:?Pass the destination for the standalone interpreter}"
notices="${2:?Pass the destination for the Python license notices}"
version=3.13.18
build=20261110
case "$(uname -m)" in
    arm64)
        triple=aarch64-apple-darwin
        checksum=11c316dfa24e1184e91de3c1434ed1d3e986c30b2d7a0273257067efe611a677
        ;;
    x86_64)
        triple=x86_64-apple-darwin
        checksum=a942bf40b7c1219bd05f57b5d449eff5c79fb5cadb781f3d08a8fa27a170e436
        ;;
    *) printf '%s\n' 'Unsupported release architecture' >&2; exit 1 ;;
esac
archive="cpython-$version+$build-$triple-pgo+lto-full.tar.zst"
source_url="https://github.com/astral-sh/python-build-standalone/releases/download/$build/$archive"
cache="${TAPO_CPYTHON_CACHE_DIR:-$PWD/.build/python-cache}"
mkdir -p "$notices" "$cache"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [[ ! -f "$cache/$archive" ]]; then
    curl --fail --location --retry 3 --output "$tmp/$archive" "$source_url"
    (cd "$tmp" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -)
    mv "$tmp/$archive" "$cache/$archive"
fi
(cd "$cache" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -)
tar -xf "$cache/$archive" -C "$tmp" python/install python/licenses python/PYTHON.json
mv "$tmp/python/install" "$runtime"
cp -R "$tmp/python/licenses" "$tmp/python/PYTHON.json" "$notices/"
{
    printf 'Binary archive: %s\nSHA-256: %s\n' "$source_url" "$checksum"
    printf 'Build sources: https://github.com/astral-sh/python-build-standalone/tree/%s\n' "$build"
    printf 'CPython sources: https://github.com/python/cpython/tree/v%s\n' "$version"
} > "$notices/BUILD.txt"
