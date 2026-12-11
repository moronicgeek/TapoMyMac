# Tapo My Mac for Android

The Android app supports TP-Link Tapo, other ONVIF cameras, and EZVIZ cameras. It can discover cameras or import them from the macOS app, display live streams, and offer pan, tilt, or zoom controls where the camera advertises them. The app receives motion and person events through ONVIF PullPoint. For EZVIZ, live view uses the configured RTSP port, while events and PTZ use ONVIF on port 80.

For a Tapo C575D, **Scan for cameras** recognizes the model, or you can select **C575D dual lens** when adding or editing a Tapo camera. Sync from Mac carries the setting across. Open the camera to switch between wide-angle and telephoto at either quality. Telephoto shows movement controls when the camera advertises them over ONVIF.

## Build and install

Use JDK 17, Android SDK 36, and Python 3.11 for the build. Open this directory in Android Studio, or build from the repository root with the Gradle wrapper:

```sh
cd android
./gradlew :app:assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

The APK runs on Android 8.0 or later and includes the camera runtime for arm64, 32-bit ARM, and x86-64. It needs no Mac or cloud service after importing the cameras. The build uses the shared Python camera bridge in the parent repository. On 16 KB Android devices, the app enables Android’s page-size compatibility mode for the bundled Python camera dependencies. [Android page-size documentation](https://developer.android.com/guide/practices/page-sizes)

## Sync cameras from a Mac

1. On the same local network, open **Manage Cameras → Share to Android → Start Sharing** in the updated macOS app.
2. On Android, open **Cameras → Sync from Mac** and select the Mac.
3. Enter the four groups of the displayed pairing code and choose **Import cameras**.

The Mac advertises only its pairing service over Bonjour. The pairing code authenticates and encrypts the camera configuration and saved accounts in transit. Android encrypts saved camera settings with a key held in Android Keystore.

Sharing ends after five minutes or when stopped from the Mac. Repeat the import to refresh settings. Mac entries update matching cameras. Phone-only cameras are kept, and removing a camera on the Mac does not remove it from the phone. Android camera edits stay on the phone.

## Events and recording playback

Allow Android notifications for background alerts. **Settings** controls ONVIF monitoring and motion and person notifications. A persistent system notification shows when monitoring is running, and **Activity** lists today's detections. For EZVIZ, **Test connection** reports the live stream and event subscription separately. Save the camera and trigger a detection to confirm it appears in **Activity**. Event delivery depends on the camera model and firmware.

Tapo events can open the matching SD-card recording once the camera has finished writing it. This uses the TP-Link sign-in password if the camera requires it. Other ONVIF alerts open Live View. Camera streams and events require a route from the phone to the camera on the local network.

## Sign a GitHub release build

The tagged **macOS and Android release** workflow builds and tests the Android release variant. Download the `android-release` artifact from the tagged workflow run. Sign its `-unsigned.apk` with the Android release keystore, which should be retained securely for updates. The APK is already aligned by Gradle.

```sh
tag=vX.Y.Z
apk="TapoMyMac-$tag-android.apk"
sha256sum -c "TapoMyMac-$tag-android-unsigned.apk.sha256"
apksigner sign --ks /path/to/release.p12 --out "$apk" "TapoMyMac-$tag-android-unsigned.apk"
apksigner verify --verbose "$apk"
sha256sum "$apk" > "$apk.sha256"
gh release upload "$tag" "$apk" "$apk.sha256"
```

Use `apksigner` from the Android SDK Build-Tools. Android requires the same signing certificate for in-place updates. If a debug APK is already installed, uninstall it before installing the first release build, then sync the cameras from the Mac again. [Android app signing](https://developer.android.com/studio/publish/app-signing).
