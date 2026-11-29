# Tapo My Mac implementation plan

## First release

Build a native Swift menu bar app that watches multiple cameras, shows their connection and activity states, sends configurable macOS notifications, and offers both live viewing and SD-card playback for an alert. A running app handles live alerts while the Mac is awake. WidgetKit refresh timing is managed by macOS.

**Design references.** Every image in this plan is a conceptual mock-up. The final macOS interface may differ from the illustrations. The written requirements describe the intended behavior.

### 1. Menu bar, settings, and notifications

- Use one menu bar icon for activity across all cameras. Keep the viewfinder shape fixed and change its center symbol and the color of the whole icon together. Show a monochrome camera when idle, a yellow motion trail for general motion, and a red person silhouette for a person. Hold the highlight for at least eight seconds from a new detection so brief events are visible. Person activity takes priority while both event types are highlighted. In the menu, show each camera by name with its connection and activity status. Show setup guidance when the camera list is empty.
- On hover, show a tooltip with one line per camera contributing to the icon. Include the camera’s display name and detection type, and mark recent activity whose detection has cleared. Include muted cameras.
- Let users add, edit, and remove cameras. Give each camera a stable identifier and save its display name, address, and ONVIF port in local preferences. Store each camera’s Camera Account credentials and optional TP-Link sign-in password in Keychain.
- Put **Mute All Notifications** and a mute toggle for each camera in the menu. Keep each camera’s mute setting when global mute is toggled. Save both kinds of mute locally so they survive an app restart.
- Keep separate app-wide toggles for general motion and person notifications. Send an alert only when its event type is enabled and both the global and source-camera mute are off. Continue watching and showing activity while muted.
- Keep machine-specific configuration, build outputs, credentials, and copied footage outside Git. Keep the repository local until publication is explicitly requested.

#### Menu bar dropdown

Click the icon to open the dropdown. Put **Mute All Notifications** above the camera list. Each camera row shows its name, activity, connection status, and a bell button that toggles its notifications. Place **Motion Notifications**, **Person Notifications**, **Alert History…**, **Manage Cameras…**, and **Quit Tapo My Mac** below the list.

Size the dropdown to the camera count up to five full rows. When there are more than five cameras, scroll the camera list while keeping the menu actions visible.

![Menu bar dropdown mock-up showing a person at Front Door and motion at muted Garden](docs/mockups/menu-bar-dropdown.png)

Give each camera its own **Live View** action, available even when there’s no active alert. Clicking the camera row during an alert opens the corresponding recording. The bell continues to control that camera’s notifications. The mock-up predates the Live View action and Alert History.

#### Alert History window

- Open **Alert History…** from the menu bar to see today’s notifications, newest first. Show the local time, camera name, and detection type for each. Show an empty state on days without notifications.
- Keep today’s notification details on the Mac so they survive an app restart. Use the Mac’s local calendar day for the Today list and clear older entries. Include notifications posted by the app. The history stores event details, and the camera supplies the video when requested.
- Open the recording from a history entry using the same camera and timestamp lookup as the original notification.

![Alert History mock-up showing today’s notifications and a View Clip button for each entry](docs/mockups/alert-history.png)

#### Manage Cameras window

Open **Manage Cameras…** from the menu bar. The sidebar lists each saved camera and its connection status. Select a camera to edit its settings, or choose **+ Add Camera** to open the form.

Choose **Scan for Cameras…** to discover nearby Tapo cameras over UDP on the local network. Selecting a new camera fills the name, address, and default ONVIF port. Enter its Camera Account credentials before testing and saving. Cameras that are already saved can be opened for editing from the results.

Enter a display name, the camera’s local IP address and ONVIF port, and its Camera Account username and password. Default the port to 2020 for Tapo. The separate TP-Link sign-in password is optional during setup and may be needed for SD-card playback. Choose **Test Connection** to check the ONVIF connection and credentials, then choose **Add Camera** to save the camera and start its watcher. Repeat for each camera.

![Manage Cameras mock-up showing two saved cameras and the Add Camera form](docs/mockups/manage-cameras.png)

### 2. ONVIF events and recovery

- Use the working Python listener as the protocol reference. Create a PullPoint subscription, pull messages with a five-second timeout and a limit of twenty, and unsubscribe when possible on shutdown. Renew before the subscription expires and recreate it if renewal or polling fails.
- Read the topic and its `Data/SimpleItem` value. Track `IsMotion` for `tns1:RuleEngine/CellMotionDetector/Motion` and `IsPeople` for `tns1:RuleEngine/PeopleDetector/People` independently.
- Track event state separately by camera and event type. Accept the first `true` and later `false` → `true` transitions. Suppress repeated `true` values and reset each type on its own `false`. Apply the same rules to messages labeled `Initialized`, since the camera used that label for real changes.
- Capture the source camera identifier and normalize the event timestamp to UTC for playback lookup. Send the notification as soon as an event qualifies and include the camera’s display name.
- Pause polling on sleep and resume on wake. Maintain one active watcher per camera through reconnects and settings changes. Retry a failing camera with bounded backoff while other cameras continue reporting.

### 3. Live view and alert playback

#### Live view

- Open the selected camera’s current RTSP feed on demand in a player window. Open in **High Quality** at the resolution delivered by the camera’s main stream, and offer **Standard** for a lighter preview. Show the current resolution, connection progress, and an error if the feed can’t open. Use the camera’s stored Camera Account credentials and connect over the local network. Stop the stream when the player closes.
- Standard Live View played on the C320WS during the local test. Verify High Quality on the same camera and check that switching streams updates the displayed resolution.
- Open **All Cameras…** from the menu bar for a resizable dashboard with one High Quality live tile per configured camera. Let each tile open the camera’s individual High Quality view. Show an error in any tile whose feed can’t open. Closing the dashboard stops its preview streams while the alert watchers keep running.

#### Alert recordings

- Use the alert’s camera identifier and event timestamp to find the finished SD-card recording whose time range contains it on the source camera. Check how the camera reports timestamps and account for measured clock offset if needed. Use the tested PyTapo listing and download path as the starting point.
- Use the notification’s event reference to open the corresponding clip. While the camera finishes saving, show a waiting state and retry for a bounded period. If the lookup yields no reliable match, show that the recording is unavailable for that alert.
- Play the downloaded clip in a native macOS window. Keep the copy in a private local cache outside the project and expire cached copies.
- Confirm the timestamp match on the C320WS before treating playback as ready. The existing download test selected the latest recording on a date and verified a 72-second, 2560 × 1440 H.264 MP4.

### 4. Verify on the Mac

- Exercise each event type, repeated `true` messages, `Initialized` transitions, and both notification settings.
- With two cameras connected, verify that each has independent event and connection state. Mute one camera and confirm that the other still sends alerts. Mute all, then unmute all and confirm that the individual mute is restored. Verify that muted cameras still show activity.
- Hover over the icon with one camera active, then with two active cameras reporting different event types. Verify that all active cameras appear by name and disappear from the tooltip as their activity clears.
- Verify subscription renewal or recreation, recovery after sleep and wake, and recovery after a network interruption.
- Open Live View for each camera while there is no active alert. Verify that the correct feed plays, a connection failure is visible, and closing the player stops the stream.
- Verify that Alert History shows today’s posted notifications in order, survives restart, rolls over on the next local day, and opens the same recording as the original notification.
- Trigger two events that produce distinguishable SD-card recordings. Compare each alert timestamp with the camera’s recording index and open both alerts. Verify that alerts from different cameras open clips from the correct source, even when event times overlap. Check what the app shows when a clip is still being saved or when no recording covers the event.
