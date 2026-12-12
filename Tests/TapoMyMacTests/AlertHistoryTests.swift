import XCTest
@testable import TapoMyMac

final class AlertHistoryTests: XCTestCase {
    @MainActor
    func testOverlappingPeopleOnDifferentLensesEachStartAnAlert() throws {
        let suite = "com.tapomymac.tests.two-lenses.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var camera = Camera()
        camera.dualLens = true
        defaults.set(try JSONEncoder().encode([camera]), forKey: "cameras")
        defaults.set(true, forKey: "globalMute")
        let watcher = Watcher(defaults: defaults)
        func report(_ source: String, active: [String]) throws {
            let payload: [String: Any] = ["kind": "event", "detection": "person", "active": !active.isEmpty,
                                         "source": source, "personSources": active]
            let data = try JSONSerialization.data(withJSONObject: payload)
            watcher.handle(try JSONDecoder().decode(HelperMessage.self, from: data), cameraID: camera.id)
        }
        try report("1", active: ["1"])
        try report("2", active: ["1", "2"])
        try report("2", active: ["1", "2"])
        XCTAssertEqual(watcher.history.count, 2)
        XCTAssertEqual(Set(watcher.history.compactMap(\.source)), ["1", "2"])
        try report("1", active: ["2"])
        XCTAssertEqual(watcher.states[camera.id]?.active, [.person])
        try report("1", active: ["1", "2"])
        XCTAssertEqual(watcher.history.count, 3)
        try report("2", active: ["1"])
        try report("1", active: [])
        XCTAssertEqual(watcher.states[camera.id]?.active, [])
    }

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
