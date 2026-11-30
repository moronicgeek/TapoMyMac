#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"
app="${TAPO_APP_BUNDLE:-$root/.build/Tapo My Mac.app}"
configuration="${TAPO_BUILD_CONFIGURATION:-debug}"
camera_python="${1:-$root/.build/camera-venv/bin/python}"
if [[ "$camera_python" != /* ]]; then
    camera_python="$root/$camera_python"
fi
if [[ ! -x "$camera_python" ]]; then
    printf '%s\n' 'Run Scripts/setup-camera-runtime.sh or pass the path to an existing camera Python environment.' >&2
    exit 1
fi

"$camera_python" -c 'import av, kasa, onvif, pytapo'
mkdir -p "$root/.build/module-cache"
export CLANG_MODULE_CACHE_PATH="$root/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$root/.build/module-cache"
swift build --disable-sandbox -c "$configuration" -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"
binary="$(swift build --show-bin-path --disable-sandbox -c "$configuration")/TapoMyMac"
icon_build="$root/.build/app-icon"
mkdir -p "$icon_build"
minimum_os="$(plutil -extract LSMinimumSystemVersion raw Support/Info.plist)"
xcrun actool Support/Assets.xcassets --compile "$icon_build" --platform macosx \
    --minimum-deployment-target "$minimum_os" --target-device mac --app-icon AppIcon \
    --output-partial-info-plist "$icon_build/partial.plist"
for pid in $(/usr/bin/pgrep -x TapoMyMac 2>/dev/null || true); do
    command_line="$(/bin/ps -ww -p "$pid" -o command= || true)"
    case "$command_line" in
        "$app/Contents/MacOS/TapoMyMac"|"$app/Contents/MacOS/TapoMyMac "*)
            printf '%s\n' 'Quit Tapo My Mac before replacing its signed app bundle.' >&2
            exit 1
            ;;
    esac
done
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/TapoMyMac"
cp Support/Info.plist "$app/Contents/Info.plist"
cp Support/camera_bridge.py "$app/Contents/Resources/camera_bridge.py"
cp "$icon_build/AppIcon.icns" "$icon_build/Assets.car" "$app/Contents/Resources/"
escaped="${camera_python//\\/\\\\}"
escaped="${escaped//\"/\\\"}"
/usr/libexec/PlistBuddy -c "Add :CameraPython string \"$escaped\"" "$app/Contents/Info.plist"
if [[ "${TAPO_DEFER_APP_SIGNING:-0}" != 1 ]]; then
    codesign --force --sign - "$app"
fi
printf '%s\n' "$app"
