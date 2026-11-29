# Tapo My Mac

Tapo My Mac is a native macOS menu bar app for watching one or more TP-Link Tapo C320WS cameras while your Mac is awake and can reach them on your home network. Open the menu to check camera activity, open a live feed, mute an individual camera, or mute all notifications. Motion and person notifications have separate controls.

Click an alert or an entry in today’s Alert History to look up the SD-card recording that covers the event time. The app waits and retries if the camera is still saving the clip.

## Project status

- Tapo My Mac connected to a C320WS, played its Standard Live View, and submitted both motion and person notifications to macOS. Both notifications appeared in Alert History.
- Local testing found two Tapo cameras, played an SD-card clip opened from Alert History, and verified the blue app icon on a camera notification.
- **All Cameras…** opens a dashboard with a High Quality live tile for each configured camera. Simultaneous High Quality playback across multiple physical cameras is still unverified.
- See [plan.md](plan.md) for the verification checklist.

## Install from a release

Open [GitHub Releases](https://github.com/moronicgeek/TapoMyMac/releases) and choose the macOS ZIP for Apple silicon (`arm64`) or Intel (`x86_64`). Unzip it, drag **Tapo My Mac** into Applications, and open it. The app needs macOS 14 or later and includes its Python camera runtime, `ffmpeg`, and `ffprobe`.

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

Pull requests and manual runs of the **macOS release** workflow build and test ad-hoc archives for both Mac architectures without uploading them. To create a draft GitHub release with Apple-notarized archives, push a `vX.Y.Z` tag after configuring these GitHub Actions repository secrets. The workflow signs and notarizes on GitHub-hosted runners.

| Secret | Value |
| --- | --- |
| `CSC_LINK` | Base64-encoded PKCS#12 containing the Developer ID Application certificate and its private key |
| `CSC_KEY_PASSWORD` | Password for the PKCS#12 file |
| `APPLE_API_KEY_ID` | App Store Connect API key ID |
| `APPLE_API_KEY_P8` | Contents of the corresponding App Store Connect API `.p8` file |
| `APPLE_API_ISSUER` | App Store Connect issuer ID |

To package on a Mac with Xcode and [uv](https://docs.astral.sh/uv/), run `Scripts/package-release.sh`. To reuse an existing local Developer ID Application identity and a [notarytool Keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow), run:

```sh
TAPO_SIGN_IDENTITY='<Developer ID Application identity>' \
TAPO_NOTARY_PROFILE='<notarytool Keychain profile>' \
Scripts/package-release.sh
```

The script writes a ZIP and SHA-256 checksum to `.build/release` for the architecture of the build Mac. A local run without a signing identity creates an `-adhoc` test archive. A signed run without a notary profile creates a `-signed-unnotarized` archive. Draft releases require notarization for both architectures.

The release's SD-card tools are built from the [official FFmpeg 8.1.3 source](https://ffmpeg.org/releases/ffmpeg-8.1.3.tar.xz) with GPL and nonfree options disabled. The app includes that exact archive, configuration, and license notices in `Contents/Resources/FFmpeg`. See [FFmpeg's redistribution checklist](https://ffmpeg.org/legal.html).

Before creating a release tag, review the bundled codec linkage and make the notices and exact corresponding source for the distributed libraries available. The separately bundled PyAV 17.1.0 wheel carries FFmpeg libraries, including x264 and x265, through its [8.1.1-2 build recipe](https://github.com/PyAV-Org/pyav-ffmpeg/tree/8.1.1-2). The source included for the SD-card tools covers FFmpeg 8.1.3; PyAV's libraries require their own review and corresponding source. Once that work is complete, set the GitHub Actions repository variable `TAPO_RELEASE_DISTRIBUTION_READY` to `true` to enable release uploads.

## Camera setup

Live events use the separate Tapo Camera Account under **Camera Settings → Advanced Settings → Camera Account**. Clip playback also requires a recording on the camera’s SD card. The playback test needed the separate TP-Link sign-in password to download the clip.

Passwords are stored in macOS Keychain. Camera names, addresses, and today’s alert details are stored in local preferences. The app temporarily caches downloaded footage outside the project while it plays. Credentials, private network details, and footage stay out of version control.
