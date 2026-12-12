import XCTest
@testable import TapoMyMac

private final class SimulatedStrip: StripControl {
    var on = true
    var color = StripColor(r: 240, g: 200, b: 180)
    var kelvin = 2700
    var reachable = true
    var colorWrites: [StripColor] = []

    var devices: [DiscoveredStrip] = []
    var scanCount = 0
    var statusHosts: [String] = []
    var writeHosts: [String] = []

    func discover() throws -> [DiscoveredStrip] {
        scanCount += 1
        return devices
    }
    func identify(_ host: String) throws -> DiscoveredStrip? {
        devices.first { $0.host == host }
    }
    func status(_ host: String) throws -> StripState {
        statusHosts.append(host)
        guard reachable else { throw StripError.noReply }
        return StripState(onOff: on ? 1 : 0, brightness: 32, color: color, colorTemInKelvin: kelvin)
    }
    func setPower(_ on: Bool, host: String) { self.on = on }
    func setColor(_ color: StripColor, kelvin: Int, host: String) {
        self.color = color
        self.kelvin = kelvin
        writeHosts.append(host)
        colorWrites.append(color)
    }
}

@MainActor
final class MotionLightTests: XCTestCase {
    private let host = "192.0.2.20"

    private func finish(_ lights: MotionLights) async {
        await withCheckedContinuation { continuation in
            lights.finish { continuation.resume() }
        }
    }

    private func state(_ lights: MotionLights) async throws -> StripState {
        try await withCheckedThrowingContinuation { continuation in
            lights.check(LightRule(host: host)) { continuation.resume(with: $0.map { $0.1 }) }
        }
    }

    private func device(_ id: String, at address: String) throws -> DiscoveredStrip {
        let data = try JSONSerialization.data(withJSONObject: [
            "msg": ["cmd": "scan", "data": ["device": id, "sku": "H61D5"]]
        ])
        return try XCTUnwrap(DiscoveredStrip(packet: data, sender: address))
    }

    func testSharedRulesMigrateAndPersistOnlyMatchingAddressChanges() async throws {
        let suite = "com.tapomymac.tests.refresh.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var front = Camera()
        var back = Camera()
        front.lightRule = LightRule(host: host)
        back.lightRule = LightRule(host: host, trigger: .motion, seconds: 32)
        defaults.set(try JSONEncoder().encode([front, back]), forKey: "cameras")
        let strip = SimulatedStrip()
        let lights = MotionLights(control: strip)
        let watcher = Watcher(defaults: defaults, lights: lights)
        strip.devices = [try device("AA:BB", at: host)]
        watcher.refreshLights(scan: true)
        await finish(lights)
        XCTAssertEqual(strip.statusHosts, [host])
        XCTAssertEqual(watcher.cameras.compactMap { $0.lightRule?.deviceID }, ["AA:BB", "AA:BB"])

        let newHost = "192.0.2.81"
        strip.devices = [try device("CC:DD", at: host), try device("AA:BB", at: newHost)]
        watcher.refreshLights()
        await finish(lights)
        let restored = Watcher(defaults: defaults).cameras.compactMap(\.lightRule)
        XCTAssertEqual(restored.map(\.host), [newHost, newHost])
        XCTAssertEqual(restored.map(\.trigger), [.person, .motion])
        XCTAssertEqual(restored.map(\.seconds), [10, 32])
        XCTAssertEqual(watcher.lightStatus(restored[0]), "Connected")
        XCTAssertEqual(strip.scanCount, 2)
        XCTAssertTrue(strip.colorWrites.isEmpty)

        strip.devices = [try device("CC:DD", at: newHost)]
        lights.trigger(restored[0])
        await finish(lights)
        XCTAssertEqual(watcher.lightStatus(restored[0]), "Offline")
        XCTAssertTrue(strip.writeHosts.isEmpty)
        XCTAssertEqual(strip.statusHosts, [host, newHost])
        strip.devices = [try device("AA:BB", at: newHost)]
        watcher.refreshLights()
        await finish(lights)
        XCTAssertEqual(watcher.lightStatus(restored[0]), "Connected")
    }

    func testAddressChangeDuringAlertRestoresOnlyTheLinkedStrip() async throws {
        let strip = SimulatedStrip()
        let lights = MotionLights(control: strip)
        let original = strip.color
        strip.devices = [try device("AA:BB", at: host)]
        let rule = LightRule(host: host, deviceID: "AA:BB")
        lights.trigger(rule)
        _ = try await state(lights)
        let newHost = "192.0.2.85"
        strip.devices = [try device("AA:BB", at: newHost), try device("CC:DD", at: host)]
        lights.trigger(LightRule(host: newHost, deviceID: "AA:BB"))
        await finish(lights)
        XCTAssertEqual(strip.writeHosts, [host, newHost])
        XCTAssertEqual(strip.colorWrites, [.amber, original])
    }

    func testSavedRuleRespondsOnlyToSelectedEventAndIgnoresNotificationMute() async throws {
        for trigger in Detection.allCases {
            let suite = "com.tapomymac.tests.lights.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var camera = Camera()
            camera.lightRule = LightRule(host: host, trigger: trigger)
            defaults.set(try JSONEncoder().encode([camera]), forKey: "cameras")
            defaults.set(true, forKey: "globalMute")
            let strip = SimulatedStrip()
            let original = strip.color
            let lights = MotionLights(control: strip)
            let watcher = Watcher(defaults: defaults, lights: lights)
            func event(_ detection: Detection, active: Bool = true) throws {
                let data = try JSONSerialization.data(withJSONObject: [
                    "kind": "event", "detection": detection.rawValue, "active": active,
                ])
                watcher.handle(try JSONDecoder().decode(HelperMessage.self, from: data), cameraID: camera.id)
            }
            try event(trigger == .person ? .motion : .person)
            let before = try await state(lights)
            XCTAssertEqual(before.color, original)
            try event(trigger, active: false)
            try event(trigger)
            try event(trigger)
            let during = try await state(lights)
            XCTAssertEqual(during.color, .amber)
            await finish(lights)
            XCTAssertEqual(strip.colorWrites, [.amber, original])
            XCTAssertEqual(strip.kelvin, 2700)
        }
    }

    func testOverlappingTriggersRestoreOffAfterTimer() async throws {
        let strip = SimulatedStrip()
        strip.on = false
        let lights = MotionLights(control: strip)
        let rule = LightRule(host: host, seconds: 1, onlyWhenOff: true)
        lights.trigger(rule)
        let during = try await state(lights)
        XCTAssertEqual(during.onOff, 1)
        try await Task.sleep(for: .milliseconds(600))
        lights.trigger(rule)
        try await Task.sleep(for: .milliseconds(600))
        let extended = try await state(lights)
        XCTAssertEqual(extended.color, .amber)
        try await Task.sleep(for: .milliseconds(500))
        let restored = try await state(lights)
        XCTAssertEqual(restored.onOff, 0)
        XCTAssertEqual(restored.colorTemInKelvin, 2700)
        XCTAssertEqual(strip.colorWrites.count, 2)
    }

    func testSceneProtectionUnreachableStripAndManualOverride() async throws {
        let strip = SimulatedStrip()
        let lights = MotionLights(control: strip)
        lights.trigger(LightRule(host: host, onlyWhenOff: true))
        await finish(lights)
        XCTAssertTrue(strip.colorWrites.isEmpty)
        strip.reachable = false
        lights.trigger(LightRule(host: host))
        await finish(lights)
        XCTAssertTrue(strip.colorWrites.isEmpty)
        strip.reachable = true
        lights.trigger(LightRule(host: host))
        _ = try await state(lights)
        let manual = StripColor(r: 0, g: 220, b: 180)
        strip.setColor(manual, kelvin: 0, host: host)
        await finish(lights)
        XCTAssertEqual(strip.color, manual)
        XCTAssertEqual(strip.colorWrites.count, 2)
    }
}
