#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
output="${1:-.build/release}"
mkdir -p "$output"
output="$(cd "$output" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/Tapo My Mac.app"
plist="$app/Contents/Info.plist"
runtime="$app/Contents/Resources/CameraRuntime"
executables="$app/Contents/MacOS"
python_version=3.13.18
python_minor="${python_version%.*}"
version="${TAPO_RELEASE_VERSION:-$(plutil -extract CFBundleShortVersionString raw Support/Info.plist)}"
build_number="${TAPO_BUILD_NUMBER:-$(plutil -extract CFBundleVersion raw Support/Info.plist)}"
signing_identity="${TAPO_SIGN_IDENTITY:--}"
notary_profile="${TAPO_NOTARY_PROFILE:-}"

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build_number" =~ ^[0-9]+$ ]]; then
    printf '%s\n' 'Use a numeric X.Y.Z app version and an integer build number.' >&2
    exit 1
fi
if [[ "$signing_identity" == - && -n "$notary_profile" ]]; then
    printf '%s\n' 'Notarization requires a Developer ID Application signing identity.' >&2
    exit 1
fi

export UV_PYTHON_INSTALL_DIR="$tmp/python"
export UV_CACHE_DIR="${UV_CACHE_DIR:-$PWD/.build/uv-cache}"
uv python install --no-bin "$python_version"
python="$(uv python find --managed-python "$python_version")"
source_runtime="$(cd "$(dirname "$python")/.." && pwd -P)"
uv pip install --python "$python" --only-binary :all: \
    --target "$source_runtime/lib/python$python_minor/site-packages" -r Support/requirements.txt 'av==17.1.0'

TAPO_APP_BUNDLE="$app" TAPO_BUILD_CONFIGURATION=release Scripts/build-app.sh "$python"
Scripts/build-ffmpeg.sh "$executables" "$app/Contents/Resources/FFmpeg"
cp Scripts/build-ffmpeg.sh "$app/Contents/Resources/FFmpeg/"
/usr/bin/ditto "$source_runtime" "$runtime"
# Keep only the interpreter entry points. Other command scripts can contain build-time shebangs.
find "$runtime/bin" -type f ! -name "python$python_minor" -delete
find "$runtime/bin" -type l ! -name python3 -delete
rm -rf "$runtime/lib/python$python_minor/site-packages/bin"
/usr/libexec/PlistBuddy -c 'Delete :CameraPython' "$plist"
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$build_number" "$plist"

sign_args=(--force --sign "$signing_identity")
variant=-adhoc
if [[ "$signing_identity" != - ]]; then
    sign_args+=(--timestamp --options runtime)
    if [[ -n "${TAPO_SIGN_KEYCHAIN:-}" ]]; then
        sign_args+=(--keychain "$TAPO_SIGN_KEYCHAIN")
    fi
    variant=-signed-unnotarized
fi

while IFS= read -r -d '' code; do
    case "$code" in
        "$runtime/bin/python$python_minor"|*.dylib|*.so) codesign "${sign_args[@]}" "$code" ;;
    esac
done < <(find "$runtime" -type f -print0)
codesign "${sign_args[@]}" "$executables/ffmpeg"
codesign "${sign_args[@]}" "$executables/ffprobe"
codesign "${sign_args[@]}" "$app"
codesign --verify --deep --strict "$app"

if [[ -n "$notary_profile" ]]; then
    notary_args=(--keychain-profile "$notary_profile")
    if [[ -n "${TAPO_SIGN_KEYCHAIN:-}" ]]; then
        notary_args+=(--keychain "$TAPO_SIGN_KEYCHAIN")
    fi
    /usr/bin/ditto -c -k --keepParent "$app" "$tmp/notarize.zip"
    xcrun notarytool submit "$tmp/notarize.zip" "${notary_args[@]}" --wait --timeout 30m
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    variant=
fi

archive="TapoMyMac-v$version-macos-$(uname -m)$variant.zip"
/usr/bin/ditto -c -k --keepParent "$app" "$tmp/$archive"

# Launch the embedded interpreter from a freshly extracted app with no developer PATH.
install_test="$tmp/Install Test"
/usr/bin/ditto -x -k "$tmp/$archive" "$install_test"
installed_app="$install_test/Tapo My Mac.app"
installed_python="$installed_app/Contents/Resources/CameraRuntime/bin/python3"
installed_executables="$installed_app/Contents/MacOS"
architecture="$(uname -m)"
codesign --verify --deep --strict "$installed_app"
lipo "$installed_executables/TapoMyMac" -verify_arch "$architecture"
lipo "$installed_python" -verify_arch "$architecture"
for tool in ffmpeg ffprobe; do
    codesign --verify --strict "$installed_executables/$tool"
    lipo "$installed_executables/$tool" -verify_arch "$architecture"
done
env -i PATH=/usr/bin:/bin "$installed_python" -IB - "$installed_app/Contents/Resources/camera_bridge.py" <<'PY'
import runpy
import sys
import av, kasa, onvif, pytapo

assert callable(runpy.run_path(sys.argv[1])["main"])
PY
env -i PATH=/usr/bin:/bin "$installed_python" -B -m unittest discover -s Tests/CameraBridge
env -i PATH="$installed_executables:/usr/bin:/bin" "$installed_python" -IB \
    Tests/CameraBridge/check_packaged_playback.py "$installed_executables"
if [[ -n "$notary_profile" ]]; then
    xcrun stapler validate "$installed_app"
    syspolicy_check distribution "$installed_app"
fi

mv "$tmp/$archive" "$output/$archive"
(cd "$output" && shasum -a 256 "$archive" > "$archive.sha256")
printf '%s\n' "$output/$archive"
