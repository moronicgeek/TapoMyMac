# Tapo My Mac

Tapo My Mac is a native macOS menu bar app for watching one or more TP-Link Tapo C320WS cameras while your Mac is awake and can reach them on your home network. Open the menu to check camera activity or mute all notifications. Open a camera’s submenu for its live feed and mute control. Motion and person notifications have separate controls.

Alert History records today’s detections even when notifications are muted. Click an alert or a history entry to look up the SD-card recording that covers the event time. The app waits and retries if the camera is still saving the clip.

## Project status

- Tapo My Mac connected to a C320WS, played its Standard Live View, and submitted both motion and person notifications to macOS. Both notifications appeared in Alert History.
- Local testing found two Tapo cameras, played an SD-card clip opened from Alert History, and verified the blue app icon on a camera notification.
- **All Cameras…** opens a dashboard with a High Quality live tile for each configured camera. Simultaneous High Quality playback across multiple physical cameras is still unverified.
- See [plan.md](plan.md) for the verification checklist.

## Govee light alerts on Mac

In Govee Home, enable **LAN Control** for the strip and connect it to the Mac’s local network. In **Manage Cameras**, select a camera and open **Govee Light Alert…**. Enable the alert and choose **Scan for Strips**. A single result fills an empty address automatically. If several devices reply, select your strip by model and address under **Scan results**. You can also enter an address manually. Choose **Check** to read the strip’s status. Select **Person detected** or **Motion detected**, a color, and a duration. Choose **Done**, then **Save Changes**. New and existing cameras start with lighting disabled.

The Mac remembers the strip’s Govee device ID and last working address. Existing rules link automatically when the strip identifies itself at the saved address. The app scans at launch and wake, checks connectivity every 30 seconds and rescans if the strip stops responding. When a linked strip moves, all cameras using it follow the new address. Open a camera’s submenu to see the connection status.

The Mac sends commands directly to the strip when the selected detection starts, including when macOS alerts are muted. A new matching event extends the current alert. At expiry, the Mac checks the strip before restoring its previous solid color or white temperature and power state. A detectable manual change takes precedence. Select **Only alert when the strip is off** to avoid interrupting animated scenes. The LAN status response does not identify the current scene. [Govee LAN guide](https://app-h5.govee.com/user-manual/wlan-guide)

## Tapo C575D

In **Manage Cameras**, scan for the C575D or choose **TP-Link Tapo** and enable **C575D dual lens**. You can also enable it on an existing camera. Enter the local Camera Account from the Tapo app and save.

When the camera reports a distinct ONVIF video source for each lens, overlapping person detections produce separate alerts. Alert History shows the source identifier supplied by the camera. If the camera sends a single combined event, the Mac can only show the camera-wide alert.

In **Live View** or **All Cameras**, switch between **Wide-angle** and **Telephoto**. On the telephoto view, movement buttons appear for the directions the camera advertises over ONVIF. Each view opens one lens at a time. High and Standard quality use RTSP streams 1 and 2 for wide-angle, and 6 and 7 for telephoto. Stream selection and PTZ profile selection have automated coverage. Physical C575D verification is pending. [TP-Link streaming guide](https://www.tp-link.com/nordic/support/faq/2680/)

## Other ONVIF cameras

In **Manage Cameras**, scan the local network or choose **Add Camera**, then select **Other ONVIF camera**. Enter the camera's local IPv4 address, ONVIF HTTP port, and ONVIF account. **Test Connection** checks that the camera responds to an event subscription. Trigger motion and person detections separately and check **Alert History**.

Live View asks the camera for its RTSP stream and uses the highest or lowest resolution profile for its first video source. Opening a notification for a generic ONVIF camera takes you to Live View. SD-card clip retrieval uses Tapo's recording interface.

The event parser recognizes a second Tapo person topic, standard ONVIF motion alarms, Axis VMD3 motion, and Reolink person events. These mappings have fixture coverage. Physical camera testing in this app has verified the Tapo C320WS. Event delivery on other models depends on firmware and which topics the camera sends through ONVIF PullPoint.

## EZVIZ cameras

Choose **EZVIZ** in **Manage Cameras** and enter the camera's local address, RTSP port, and device account. Live View uses RTSP. The app checks for events and PTZ over local ONVIF on port 80 using the same device account.

**Test Connection** reports live video and the ONVIF event subscription separately. A successful subscription confirms the connection. To verify alert delivery, save the camera, trigger motion or person detection, and check **Alert History**. Alerts open Live View. The events available through PullPoint depend on the exact model and firmware. [EZVIZ ONVIF compatibility](https://support.ezviz.com/faq/article/Whether-EZVIZ-devices-support-ONVIF-protocol)

## Install from a release

Open [GitHub Releases](https://github.com/moronicgeek/TapoMyMac/releases) and choose the macOS ZIP for Apple silicon (`arm64`) or Intel (`x86_64`). Unzip it, drag **Tapo My Mac** into Applications, and open it. The app needs macOS 14 or later and includes its Python camera runtime, `ffmpeg`, and `ffprobe`.

Tapo My Mac is licensed under [GPLv3](LICENSE). Each release includes a corresponding source archive for each installer. Third-party components retain their own licenses.

## Build and run locally

Use macOS 14 or later, Swift 6 from Xcode, Python 3.11 or later, and FFmpeg on your local PATH for SD-card downloads. The built app uses a project-local Python environment for ONVIF, live video decoding, and SD-card retrieval.

```sh
Scripts/setup-camera-runtime.sh
Scripts/build-app.sh
open '.build/Tapo My Mac.app'
```

Open **Manage Cameras…** from the menu bar. Choose **Scan for Cameras…** on your local network or enter the camera’s local IPv4 address and ONVIF port manually. Enter the camera’s Tapo Camera Account, choose **Test Connection**, then **Add Camera**. Allow local network access and notifications if macOS prompts you.

To start watching automatically when you sign in, turn on **Launch at Login** in the menu. If macOS requires approval, choose **Approve in Login Items…**.

## Package a release

### Sign and notarize locally

Install Xcode, [uv](https://docs.astral.sh/uv/), and `pkg-config` (provided by `pkgconf`) on the build Mac. Use the existing Developer ID Application identity shown by `security find-identity -v -p codesigning`.

Create a local Apple notary profile in Terminal. Use the Apple Developer account and team associated with the signing certificate. To use an Apple Account, press Return at the API key path prompt, then enter an [app-specific password](https://support.apple.com/en-us/102654) at the secure password prompt. You can also provide the path to an existing App Store Connect API key. Apple validates the credentials and stores them in Keychain. [Apple's notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow).

```sh
xcrun notarytool store-credentials tapo-release
```

Build with the identity and Keychain profile. The script submits the signed app to Apple, staples the ticket, and checks the packaged app with Gatekeeper.

```sh
TAPO_SIGN_IDENTITY='<Developer ID Application identity>' \
TAPO_NOTARY_PROFILE=tapo-release \
Scripts/package-release.sh
```

The script writes a ZIP and SHA-256 checksum to `.build/release` for the architecture of the build Mac. Running `Scripts/package-release.sh` on its own creates an `-adhoc` test archive. Setting only the signing identity creates a `-signed-unnotarized` archive.

### Sign and notarize in GitHub Actions

Pull requests and manual runs of the **macOS and Android release** workflow test ad-hoc archives for both Mac architectures and build the Android release variant. Pushing a `vX.Y.Z` tag builds Apple-notarized archives and an Android release APK. The workflow opens a draft GitHub release and makes the unsigned APK available to the release maintainer for local signing. After configuring these GitHub Actions repository secrets and completing the redistribution review below, see the [Android signing instructions](android/README.md#sign-a-github-release-build) for the last step.

Export the **Developer ID Application** identity from Keychain Access as a password-protected PKCS#12 file. Use an [App Store Connect team API key](https://developer.apple.com/documentation/appstoreconnectapi/creating-api-keys-for-app-store-connect-api) for notarization. Add the values under **Settings → Secrets and variables → Actions** in the repository. Keep the credential files outside the checkout. [GitHub's signing setup](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications).

| Secret | Value |
| --- | --- |
| `CSC_LINK` | Base64-encoded PKCS#12 containing the Developer ID Application certificate and its private key |
| `CSC_KEY_PASSWORD` | Password for the PKCS#12 file |
| `APPLE_API_KEY_ID` | App Store Connect API key ID |
| `APPLE_API_KEY_P8` | Contents of the corresponding App Store Connect API `.p8` file |
| `APPLE_API_ISSUER` | App Store Connect issuer ID |

### Third-party redistribution

The release builds its SD-card tools and shared libraries from [FFmpeg 8.1.3 source](https://ffmpeg.org/releases/ffmpeg-8.1.3.tar.xz) with GPL and nonfree options disabled. It builds PyAV from source against those same libraries. Exact source archives, build configuration, license notices, and the Python package inventory are bundled in `Contents/Resources/ThirdParty`. [FFmpeg's redistribution checklist](https://ffmpeg.org/legal.html).

Before creating a release tag, complete the [third-party redistribution review](Support/ThirdPartyRuntime.md), including python-kasa and the native code in the other Python packages. Once the review and any required source distribution are complete, set the GitHub Actions repository variable `TAPO_RELEASE_DISTRIBUTION_READY` to `true` to enable release uploads.

## Camera setup

Live events use the separate Tapo Camera Account under **Camera Settings → Advanced Settings → Camera Account**. Clip playback also requires a recording on the camera’s SD card. The playback test needed the separate TP-Link sign-in password to download the clip.

Passwords are stored in macOS Keychain. Camera names, addresses, and today’s alert details are stored in local preferences. The app temporarily caches downloaded footage outside the project while it plays. Credentials, private network details, and footage stay out of version control.

## Android companion

The [Android project](android/) supports Tapo, other ONVIF, and EZVIZ cameras. To import the Mac's cameras over your local network, open **Manage Cameras → Share to Android**, start sharing, then choose **Sync from Mac** on the phone. See the [Android build and setup instructions](android/README.md).
