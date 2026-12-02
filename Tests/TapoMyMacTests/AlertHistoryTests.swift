import XCTest
@testable import TapoMyMac

final class AlertHistoryTests: XCTestCase {
    @MainActor
    func testMutedDetectionsAreSavedOnceAndRestored() async throws {
        let event = try JSONDecoder().decode(
            HelperMessage.self,
            from: Data(#"{"kind":"event","detection":"motion","active":true}"#.utf8)
        )
        for (reason, globalMute, cameraMute, motionAlerts) in [
            ("global mute", true, false, true),
            ("camera mute", false, true, true),
            ("motion notifications off", false, false, false),
        ] {
            let suite = "com.tapomymac.tests.history.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var camera = Camera()
            camera.name = "Front Yard"
            camera.muted = cameraMute
            defaults.set(try JSONEncoder().encode([camera]), forKey: "cameras")
            defaults.set(globalMute, forKey: "globalMute")
            defaults.set(motionAlerts, forKey: "motionAlerts")

            let watcher = Watcher(defaults: defaults)
            watcher.handle(event, cameraID: camera.id)
            watcher.handle(event, cameraID: camera.id)

            XCTAssertEqual(watcher.history.map(\.detection), [.motion], reason)
            XCTAssertEqual(Watcher(defaults: defaults).history.map(\.cameraID), [camera.id], reason)
        }
    }
}
