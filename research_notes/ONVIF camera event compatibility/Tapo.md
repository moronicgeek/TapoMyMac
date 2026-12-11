# Tapo ONVIF camera event compatibility

## Which Tapo cameras are the best candidates for motion and person alerts?

### Takeaway

The C225 V2 produced the same two topic and field combinations as the locally verified C320WS. The C520WS is a good outdoor test for a person-topic alias that the app currently misses. C325WB, C220, C720, and C560WS have evidence of ONVIF event delivery, with varying evidence for the exact payloads and the subscription method.

### Cited Findings

| Model and revision | Event evidence | Assessment for Tapo My Mac |
| --- | --- | --- |
| C320WS, local hardware | PullPoint returned `RuleEngine/CellMotionDetector/Motion` with `IsMotion` and `RuleEngine/PeopleDetector/People` with `IsPeople`. Both toggled. Repeated `true` events arrived with `PropertyOperation=Initialized`. Local proof supplied in the project brief. A separate owner also lists an EU V2.2 at firmware `1.3.5 Build 250522 Rel.4563n` among models tested. [Monitor author’s camera list](https://github.com/digitaltrails/onvifeye#cameras-and-camera-firmware) | Locally verified baseline. The local proof did not record its hardware or firmware revision. |
| C225 V2, firmware `1.1.0` build `250115` | An owner posted `RuleEngine/PeopleDetector/People` with `IsPeople=false` and `RuleEngine/CellMotionDetector/Motion` with `IsMotion=true` from their ONVIF monitor. The author reports people events appeared after the firmware update. [Original event logs](https://community.tp-link.com/en/home/forum/topic/737798), [monitor source](https://github.com/digitaltrails/onvifeye) | Both posted event pairs match the existing parser. First indoor model to test end to end. |
| C520WS, January 2025 capture of unspecified revision | Owner posted `RuleEngine/CellMotionDetector/People` with `IsPeople=true` and `RuleEngine/CellMotionDetector/LineCross` with `IsLineCross=true`, both `Changed`. A second tester on V2.0 firmware `1.2.6 Build 260528 Rel.60422n` captured the standard motion pair `RuleEngine/CellMotionDetector/Motion` and `IsMotion=true` via webhook, saw motion and person delivery, and had PullPoint management errors when using both subscriptions. [Owner event traces, Jan 3](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control/issues/304?timeline_page=1), [V2.0 packet capture](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control/discussions/820) | Add the person alias after a fixture test, then confirm both event types via a PullPoint-only session. Validate a real `false` and check for replayed timestamps. |
| C325WB | TP-Link support confirmed ONVIF person, pet and vehicle detection in a V1 thread. An owner reported receiving person and vehicle detections, saw `PeopleDetector` listed by `GetEventProperties`, and posted a delivered `RuleEngine/TPSmartEventDetector/TPSmartEvent` event with `IsVehicle=true`. Another owner’s motion issue cleared after a QNAP client update. [TP-Link support response](https://community.tp-link.com/en/smart-home/forum/topic/732150?moduleId=613), [owner reports and vehicle trace](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control/issues/304?timeline_page=1), [QNAP compatibility report](https://community.tp-link.com/en/smart-home/forum/topic/782952) | Good outdoor follow-up. Record exact motion and person topic/field pairs and the transport before claiming compatibility. |
| C220 | An owner reported only motion over PullPoint and posted `RuleEngine/CellMotionDetector/People` with `IsPeople=true` via push notifications. [Owner’s transport comparison, Feb 12](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control/issues/304?timeline_page=1) | Key test for a delivery-mode difference. A parser alias can only help if the camera sends person events over the app’s subscription. |
| C720 | Owner found `RuleEngine/CellMotionDetector/People` with `IsPeople=true` while Home Assistant expected the alternative person topic. That owner’s `GetEventProperties` included a `PeopleDetector` group, illustrating the distinction between the advertised group and reported delivered path. [Owner event trace and topic inventory, Jan 3–4](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control/issues/304?timeline_page=1) | Another candidate for the same alias. Verify PullPoint delivery and firmware. |
| C560WS | An owner queried `GetEventProperties` and saw the motion, people, tamper, intrusion, line-cross and smart-event groups. They later received people and motion events using a direct Node.js ONVIF client. The post gives the descriptor names `IsMotion` and `IsPeople`. [Owner’s tests](https://discourse.nodered.org/t/tapo-c560ws-onvif-event-node-not-working/100594) | Confirm the actual delivered topics and boolean transitions via the app’s PullPoint client. |
| C125 V1, EU firmware `1.3.2 Build 241122 Rel 43589n` | Listed as tested by the same PullPoint monitor author as the C225. The examples in the monitor README cover multiple models. [Monitor author’s camera list](https://github.com/digitaltrails/onvifeye#cameras-and-camera-firmware) | Good candidate for an indoor fixed camera. Exact per-model payloads and app behavior still need a dedicated capture. |

### Inferences

- Prioritize the C225 V2 for a camera that appears to fit today’s parser and the C520WS for expanding outdoor compatibility. The C220 is a useful separate test of pull versus push delivery.
- ONVIF Profile S support establishes a protocol starting point. It leaves open which detector topics are available, which payload a camera emits, and whether the app receives it in PullPoint. TP-Link lists ONVIF Profile S support for most non-battery Tapo cameras, and ONVIF conformance is tied to a specific product and firmware. [Tapo ONVIF FAQ](https://www.tapo.com/us/faqs/tapo-camera-onvif-and-rtsp-common-questions-answered), [ONVIF product lookup](https://www.onvif.org/conformant-products/)

### Gaps

Further tests need to record model, region, hardware revision, firmware, enabled detection settings, and delivery method. Only the C320WS has been verified in Tapo My Mac. ONVIF event support alone tells us nothing about timestamp-matched SD-card clip retrieval on those other models.

## What would compatibility work look like in this app?

### Takeaway

Start with an exact alias for `RuleEngine/CellMotionDetector/People` paired with `IsPeople`. Test real PullPoint delivery before advertising support. Keep a small mapping of topic and field pairs as cameras are verified.

### Cited Findings

- `Support/camera_bridge.py` maps the last colon-delimited portion of a topic to an expected field. It currently recognizes only the two C320WS topic and field pairs, accepts textual or numeric booleans, and does not filter by `PropertyOperation`. The C520WS and C720 traces show why the same field needs an additional topic mapping. [Captured topic variants](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control/issues/304?timeline_page=1)
- `GetEventProperties` describes the available event topics and message fields. `CreatePullPointSubscription` and `PullMessages` establish whether the configured camera actually delivers those events through the app’s normal connection. [ONVIF Core specification](https://www.onvif.org/onvif/specs/core/ONVIF-Core-Specification.pdf)

### Inferences

1. Start by recording `GetDeviceInformation` and `GetEventProperties`. Open a single unfiltered PullPoint subscription and independently trigger general motion and person detection. Save minimal fixtures containing topic path, data name/value, property operation, and relative timing. Leave credentials, addresses, tokens, and video out of fixtures.
2. Test activation, clearing, repeat `true`, `Initialized` changes, renewal, and reconnects. The C520WS V2 owner’s webhook replay is a reason to capture timestamps when investigating stale state. [V2.0 owner capture](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control/discussions/820)
3. Expose receipt of a successful pull and receipt of a recognized detection as separate status signals. A camera that returns empty polls is connected, and an unknown event type can be diagnosed by its topic and field.

### Gaps

It remains unknown whether newer C220 firmware delivers people over PullPoint or whether C520WS V2 produces the reported alias over PullPoint. Treat push notification support as follow-up work if current firmware and controlled testing demonstrate the need.
