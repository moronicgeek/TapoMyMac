import AppKit
import XCTest
@testable import TapoMyMac

final class CameraMenuTests: XCTestCase {
    @MainActor
    func testCameraSubmenuActionsAndLiveAlertState() async throws {
        let suite = "com.tapomymac.tests.menu.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var front = Camera()
        front.name = "Front Yard"
        var lounge = Camera()
        lounge.name = "Lounge"
        lounge.kind = .ezviz
        defaults.set(try JSONEncoder().encode([front, lounge]), forKey: "cameras")
        defaults.set(true, forKey: "globalMute")

        let watcher = Watcher(defaults: defaults)
        var openedCamera: UUID?
        var openedAlert: CameraAlert?
        var openedHistory = false
        let cameraMenu = CameraMenu(
            watcher: watcher,
            showCameras: {},
            showDashboard: {},
            showHistory: { openedHistory = true },
            showLive: { openedCamera = $0.id },
            showClip: { openedAlert = $0 },
            quit: {}
        )

        let frontItem = try cameraItem(front, in: cameraMenu.menu)
        let frontMenu = try XCTUnwrap(frontItem.submenu)
        XCTAssertTrue(frontItem.isEnabled)
        let clip = try XCTUnwrap(frontMenu.item(withTitle: "View Alert Clip"))
        XCTAssertFalse(clip.isEnabled)
        let loungeMenu = try XCTUnwrap(cameraItem(lounge, in: cameraMenu.menu).submenu)
        XCTAssertNil(loungeMenu.item(withTitle: "View Alert Clip"))

        try select("Live View", in: frontMenu)
        XCTAssertEqual(openedCamera, front.id)
        try select("Alert History…", in: cameraMenu.menu)
        XCTAssertTrue(openedHistory)

        let detection = try JSONDecoder().decode(
            HelperMessage.self, from: Data(#"{"kind":"event","detection":"person","active":true}"#.utf8)
        )
        watcher.handle(detection, cameraID: front.id)
        cameraMenu.updateCameraStates()
        XCTAssertTrue(clip.isEnabled)
        try select("View Alert Clip", in: frontMenu)
        XCTAssertEqual(openedAlert?.cameraID, front.id)
        XCTAssertEqual(openedAlert?.detection, .person)

        try select("Mute Notifications", in: frontMenu)
        cameraMenu.menuNeedsUpdate(cameraMenu.menu)
        let updatedFront = try XCTUnwrap(cameraItem(front, in: cameraMenu.menu).submenu)
        XCTAssertEqual(updatedFront.item(withTitle: "Mute Notifications")?.state, .on)
        XCTAssertEqual(cameraMenu.menu.item(withTitle: "Mute All Notifications")?.state, .on)
    }

    @MainActor
    private func cameraItem(_ camera: Camera, in menu: NSMenu) throws -> NSMenuItem {
        try XCTUnwrap(menu.items.first { ($0.representedObject as? Camera)?.id == camera.id })
    }

    @MainActor
    private func select(_ title: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title))
        XCTAssertTrue(item.isEnabled)
        let target = try XCTUnwrap(item.target as? NSObject)
        let action = try XCTUnwrap(item.action)
        _ = target.perform(action, with: item)
    }
}
