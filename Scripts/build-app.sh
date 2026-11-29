#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"
app="$root/.build/Tapo My Mac.app"
camera_python="${1:-$root/.build/camera-venv/bin/python}"
if [[ "$camera_python" != /* ]]; then
    camera_python="$root/$camera_python"
fi
if [[ ! -x "$camera_python" ]]; then
    printf '%s\n' 'Run Scripts/setup-camera-runtime.sh or pass the path to an existing camera Python environment.' >&2
    exit 1
fi

"$camera_python" -c 'import onvif, pytapo, av'
mkdir -p "$root/.build/module-cache"
export CLANG_MODULE_CACHE_PATH="$root/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$root/.build/module-cache"
swift build --disable-sandbox -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"
binary="$(swift build --show-bin-path --disable-sandbox)/TapoMyMac"
icon_build="$root/.build/app-icon"
mkdir -p "$icon_build"
minimum_os="$(plutil -extract LSMinimumSystemVersion raw Support/Info.plist)"
xcrun actool Support/Assets.xcassets --compile "$icon_build" --platform macosx \
    --minimum-deployment-target "$minimum_os" --target-device mac --app-icon AppIcon \
    --output-partial-info-plist "$icon_build/partial.plist"
if /usr/bin/pgrep -x TapoMyMac >/dev/null 2>&1; then
    printf '%s\n' 'Quit Tapo My Mac before replacing its signed app bundle.' >&2
    exit 1
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/TapoMyMac"
cp Support/Info.plist "$app/Contents/Info.plist"
cp Support/camera_bridge.py "$app/Contents/Resources/camera_bridge.py"
cp "$icon_build/AppIcon.icns" "$icon_build/Assets.car" "$app/Contents/Resources/"
escaped="${camera_python//\\/\\\\}"
escaped="${escaped//\"/\\\"}"
/usr/libexec/PlistBuddy -c "Add :CameraPython string \"$escaped\"" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
printf '%s\n' "$app"
