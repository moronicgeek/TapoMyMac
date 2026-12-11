import XCTest
@testable import TapoMyMac

final class CameraStateTests: XCTestCase {
    func testExistingCameraDecodesAsTapoAndGenericCameraRoundTrips() throws {
        let oldProfile = """
            {"id":"00000000-0000-0000-0000-000000000001","name":"Front","host":"192.0.2.1","port":2020,"muted":true}
            """
        var camera = try JSONDecoder().decode(Camera.self, from: Data(oldProfile.utf8))
        XCTAssertEqual(camera.kind, .tapo)
        XCTAssertFalse(camera.hasDualLens)
        camera.dualLens = true
        XCTAssertTrue(try JSONDecoder().decode(Camera.self, from: JSONEncoder().encode(camera)).hasDualLens)
        XCTAssertTrue(camera.muted)
        camera.kind = .onvif
        XCTAssertFalse(camera.hasDualLens)
        let updatedProfile = try JSONEncoder().encode(camera)
        XCTAssertEqual(try JSONDecoder().decode(Camera.self, from: updatedProfile), camera)
    }

    func testShortEventsKeepTheirIconColorUntilOrdinaryExpiry() {
        let start = Date(timeIntervalSince1970: 100)
        var camera = CameraState()
        XCTAssertTrue(camera.record(.motion, active: true, receivedAt: start))
        XCTAssertFalse(camera.record(.motion, active: false, receivedAt: start.addingTimeInterval(1)))
        XCTAssertTrue(camera.active.isEmpty)
        let later = camera.iconActivity(at: start.addingTimeInterval(2))
        XCTAssertEqual(later.detections, [.motion])
        XCTAssertEqual(later.expiresAt, start.addingTimeInterval(CameraState.minimumHighlight))
        XCTAssertTrue(camera.iconActivity(at: start.addingTimeInterval(CameraState.minimumHighlight)).detections.isEmpty)
    }

    func testRepeatedActivityIsDeduplicatedPerCameraAndType() {
        var front = CameraState()
        var garden = CameraState()

        XCTAssertTrue(front.record(.motion, active: true))
        XCTAssertFalse(front.record(.motion, active: true))
        XCTAssertTrue(front.record(.person, active: true))
        XCTAssertTrue(garden.record(.motion, active: true))
        XCTAssertFalse(front.record(.motion, active: false))
        XCTAssertTrue(front.active == [.person])
        XCTAssertTrue(garden.active == [.motion])
        XCTAssertTrue(front.record(.motion, active: true))
    }

    func testClearingTheDisplayOnReconnectPreservesDeduplication() {
        var camera = CameraState()

        XCTAssertTrue(camera.record(.person, active: true))
        camera.active = []
        XCTAssertFalse(camera.record(.person, active: true))
        XCTAssertTrue(camera.active == [.person])
        XCTAssertFalse(camera.record(.person, active: false))
        XCTAssertTrue(camera.record(.person, active: true))
    }
}
