# Tapo My Mac

Tapo My Mac is a native macOS menu bar app for watching one or more TP-Link Tapo C320WS cameras while your Mac is awake and can reach them on your home network. Open the menu to check camera activity, open a live feed, mute an individual camera, or mute all notifications. Motion and person notifications have separate controls.

Click an alert or an entry in today’s Alert History to look up the SD-card recording that covers the event time. The app waits and retries if the camera is still saving the clip.

## Project status

- Tapo My Mac connected to a C320WS, played its Standard Live View, and submitted both motion and person notifications to macOS. Both notifications appeared in Alert History.
- Local testing found two Tapo cameras, played an SD-card clip opened from Alert History, and verified the blue app icon on a camera notification.
- **All Cameras…** opens a dashboard with a High Quality live tile for each configured camera. Simultaneous High Quality playback across multiple physical cameras is still unverified.
- See [plan.md](plan.md) for the verification checklist.

## Build and run locally

Use macOS 14 or later, Swift 6 from Xcode, Python 3.11 or later, and FFmpeg on your local PATH for SD-card downloads. The built app uses a project-local Python environment for ONVIF, live video decoding, and SD-card retrieval.

```sh
Scripts/setup-camera-runtime.sh
Scripts/build-app.sh
open '.build/Tapo My Mac.app'
```

Open **Manage Cameras…** from the menu bar. Choose **Scan for Cameras…** on your local network or enter the camera’s local IPv4 address and ONVIF port manually. Enter the camera’s Tapo Camera Account, choose **Test Connection**, then **Add Camera**. Allow local network access and notifications if macOS prompts you.

## Camera setup

Live events use the separate Tapo Camera Account under **Camera Settings → Advanced Settings → Camera Account**. Clip playback also requires a recording on the camera’s SD card. The playback test needed the separate TP-Link sign-in password to download the clip.

Passwords are stored in macOS Keychain. Camera names, addresses, and today’s alert details are stored in local preferences. The app temporarily caches downloaded footage outside the project while it plays. Credentials, private network details, and footage stay out of version control.
