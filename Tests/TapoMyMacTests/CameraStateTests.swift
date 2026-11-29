import XCTest
@testable import TapoMyMac

final class CameraStateTests: XCTestCase {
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
