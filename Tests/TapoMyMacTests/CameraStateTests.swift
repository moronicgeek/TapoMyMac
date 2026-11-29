import XCTest
@testable import TapoMyMac

final class CameraStateTests: XCTestCase {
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
