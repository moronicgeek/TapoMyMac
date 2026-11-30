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
frameworks="$app/Contents/Frameworks"
third_party="$app/Contents/Resources/ThirdParty"
python_minor=3.13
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

export UV_CACHE_DIR="${UV_CACHE_DIR:-$PWD/.build/uv-cache}"
source_runtime="$tmp/python"
Scripts/prepare-release-python.sh "$source_runtime" "$third_party/Python"
python="$source_runtime/bin/python3"
site_packages="lib/python$python_minor/site-packages"
Scripts/build-ffmpeg.sh "$executables" "$third_party/FFmpeg" "$tmp/ffmpeg"
Scripts/build-pyav.sh "$python" "$tmp/ffmpeg" "$tmp/wheels" "$third_party/PyAV"
uv pip install --python "$python" --only-binary :all: \
    --target "$source_runtime/$site_packages" -r Support/requirements.txt "$tmp/wheels/"av-*.whl

cp Support/ThirdPartyRuntime.md "$third_party/"
cp LICENSE "$third_party/Tapo-My-Mac-LICENSE.txt"
cp Scripts/build-ffmpeg.sh "$third_party/FFmpeg/"
cp Scripts/build-pyav.sh "$third_party/PyAV/"
cp Scripts/prepare-release-python.sh "$third_party/Python/"
mkdir -p "$frameworks"
cp -P "$tmp/ffmpeg/lib/"*.dylib "$frameworks/"
/usr/bin/ditto "$source_runtime" "$runtime"
# Keep only the interpreter entry points. Other command scripts can contain build-time shebangs.
find "$runtime/bin" -type f ! -name "python$python_minor" -delete
find "$runtime/bin" -type l ! -name python3 -delete
rm -rf "${runtime:?}/${site_packages:?}/bin"
install_name_tool -add_rpath '@executable_path/../../../Frameworks' "$runtime/bin/python$python_minor"
codesign --force --sign - "$runtime/bin/python$python_minor"
for tool in ffmpeg ffprobe; do
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$executables/$tool"
done
# Sign the release bundle only after all its nested executables and libraries are signed.
TAPO_APP_BUNDLE="$app" TAPO_BUILD_CONFIGURATION=release TAPO_DEFER_APP_SIGNING=1 \
    Scripts/build-app.sh "$runtime/bin/python3"
env -i PATH=/usr/bin:/bin "$runtime/bin/python3" -IB Tests/CameraBridge/check_packaged_codecs.py "$app"
"$runtime/bin/python3" -IB Scripts/inventory-released-python.py \
    "$runtime/$site_packages" "$third_party/Python-Packages.tsv"
source_archive="TapoMyMac-v$version-macos-$(uname -m)-source.tar.gz"
if [[ "${TAPO_RELEASE_SOURCES:-0}" == 1 || -n "$notary_profile" ]]; then
    "$runtime/bin/python3" -IB Scripts/collect-release-sources.py \
        "$runtime/$site_packages" "$third_party" "$tmp/source"
    git archive --format=tar --prefix=TapoMyMac/ HEAD | tar -xf - -C "$tmp/source"
    tar -czf "$tmp/$source_archive" -C "$tmp" source
fi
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
done < <(find "$runtime" "$frameworks" -type f -print0)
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
    xcrun notarytool submit "$tmp/notarize.zip" "${notary_args[@]}" --wait --timeout 30m \
        --output-format json > "$tmp/notary-result.json"
    cat "$tmp/notary-result.json"
    if [[ "$(plutil -extract status raw "$tmp/notary-result.json")" != Accepted ]]; then
        submission="$(plutil -extract id raw "$tmp/notary-result.json")"
        xcrun notarytool log "$submission" "${notary_args[@]}"
        exit 1
    fi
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
env -i PATH=/usr/bin:/bin "$installed_python" -IB Tests/CameraBridge/check_packaged_codecs.py "$installed_app"
env -i PATH="$installed_executables:/usr/bin:/bin" "$installed_python" -IB \
    Tests/CameraBridge/check_packaged_playback.py "$installed_executables"
env -i PATH=/usr/bin:/bin "$installed_python" -B Tests/CameraBridge/check_packaged_rtsp.py
if [[ -n "$notary_profile" ]]; then
    xcrun stapler validate "$installed_app"
    syspolicy_check distribution "$installed_app"
fi

mv "$tmp/$archive" "$output/$archive"
(cd "$output" && shasum -a 256 "$archive" > "$archive.sha256")
if [[ -f "$tmp/$source_archive" ]]; then
    mv "$tmp/$source_archive" "$output/$source_archive"
    (cd "$output" && shasum -a 256 "$source_archive" > "$source_archive.sha256")
fi
printf '%s\n' "$output/$archive"
