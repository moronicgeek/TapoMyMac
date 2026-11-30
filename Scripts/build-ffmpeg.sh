#!/bin/bash
set -euo pipefail

version=8.1.3
archive="ffmpeg-$version.tar.xz"
checksum=7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3
source_url="https://ffmpeg.org/releases/$archive"
binary_dir="${1:?Pass the destination for ffmpeg and ffprobe}"
source_dir="${2:?Pass the destination for the source and license notices}"
prefix="${3:?Pass the destination for the shared FFmpeg build}"
cache="${TAPO_FFMPEG_CACHE_DIR:-$PWD/.build/ffmpeg-cache}"
mkdir -p "$binary_dir" "$source_dir" "$cache"
binary_dir="$(cd "$binary_dir" && pwd -P)"
source_dir="$(cd "$source_dir" && pwd -P)"
cache="$(cd "$cache" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
arch="$(uname -m)"
jobs="$(sysctl -n hw.logicalcpu 2>/dev/null || printf '4')"

if [[ ! -f "$cache/$archive" ]]; then
    curl --fail --location --retry 3 --output "$tmp/$archive" "$source_url"
    (cd "$tmp" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -)
    mv "$tmp/$archive" "$cache/$archive"
fi
(cd "$cache" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -)
tar -xf "$cache/$archive" -C "$tmp"

cd "$tmp/ffmpeg-$version"
export MACOSX_DEPLOYMENT_TARGET=14.0
./configure \
    --arch="$arch" \
    --prefix="$prefix" \
    --install-name-dir=@rpath \
    --extra-cflags="-arch $arch" \
    --extra-ldflags="-arch $arch -Wl,-headerpad_max_install_names" \
    --disable-everything \
    --disable-autodetect \
    --disable-doc \
    --disable-debug \
    --disable-x86asm \
    --disable-ffplay \
    --disable-gpl \
    --disable-nonfree \
    --disable-static \
    --enable-shared \
    --enable-protocol=file,rtp,tcp,udp \
    --enable-demuxer=mjpeg,mov,mpegts,pcm_alaw,pcm_mulaw,rtsp \
    --enable-muxer=mp4 \
    --enable-decoder=aac,h264,hevc,mjpeg,pcm_alaw,pcm_mulaw \
    --enable-encoder=aac,mjpeg \
    --enable-parser=aac,h264,hevc,mjpeg \
    --enable-bsf=aac_adtstoasc,extract_extradata \
    --enable-filter=aresample
make -j "$jobs" install

install -m 755 ffmpeg ffprobe "$binary_dir/"
cp LICENSE.md COPYING.LGPLv2.1 COPYING.LGPLv3 CREDITS "$source_dir/"
cp "$cache/$archive" "$source_dir/"
{
    printf 'Source: %s\nSHA-256: %s\nmacOS deployment target: %s\n' "$source_url" "$checksum" "$MACOSX_DEPLOYMENT_TARGET"
    printf 'Build: Scripts/build-ffmpeg.sh (from the matching Tapo My Mac release source)\n'
    DYLD_LIBRARY_PATH="$prefix/lib" "$binary_dir/ffmpeg" -buildconf 2>&1
} > "$source_dir/BUILD.txt"
