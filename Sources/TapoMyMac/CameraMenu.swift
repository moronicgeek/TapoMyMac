import AppKit
import ServiceManagement

@MainActor
private final class LaunchAtLogin {
    private let service = SMAppService.mainApp
    private(set) var status = SMAppService.Status.notRegistered
    private(set) var errorMessage: String?

    var registered: Bool {
        status == .enabled || status == .requiresApproval
    }

    func refresh() {
        status = service.status
    }

    func setRegistered(_ enabled: Bool) {
        refresh()
        guard enabled != registered else { return }
        errorMessage = nil
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }
}

@MainActor
final class CameraMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()

    private let watcher: Watcher
    private let loginItem = LaunchAtLogin()
    private let showCameras: () -> Void
    private let showDashboard: () -> Void
    private let showHistory: () -> Void
    private let showLive: (Camera) -> Void
    private let showClip: (CameraAlert) -> Void
    private let quit: () -> Void
    private static let clipCommandTag = 1
    private static let lightStatusTag = 2

    init(
        watcher: Watcher,
        showCameras: @escaping () -> Void,
        showDashboard: @escaping () -> Void,
        showHistory: @escaping () -> Void,
        showLive: @escaping (Camera) -> Void,
        showClip: @escaping (CameraAlert) -> Void,
        quit: @escaping () -> Void
    ) {
        self.watcher = watcher
        self.showCameras = showCameras
        self.showDashboard = showDashboard
        self.showHistory = showHistory
        self.showLive = showLive
        self.showClip = showClip
        self.quit = quit
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        menuNeedsUpdate(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        loginItem.refresh()
        menu.removeAllItems()
        menu.addItem(command("Mute All Notifications", checked: watcher.globalMute) { [watcher] in
            watcher.globalMute.toggle()
        })
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Cameras"))
        if watcher.cameras.isEmpty {
            menu.addItem(information("No cameras configured"))
        }
        for camera in watcher.cameras {
            menu.addItem(cameraItem(camera))
        }
        updateCameraStates()

        menu.addItem(.separator())
        menu.addItem(command("Motion Notifications", checked: watcher.motionAlerts) { [watcher] in
            watcher.motionAlerts.toggle()
        })
        menu.addItem(command("Person Notifications", checked: watcher.personAlerts) { [watcher] in
            watcher.personAlerts.toggle()
        })
        menu.addItem(.separator())
        menu.addItem(command("All Cameras…", action: showDashboard))
        menu.addItem(command("Alert History…", action: showHistory))
        menu.addItem(command("Manage Cameras…", action: showCameras))
        menu.addItem(command("Launch at Login", checked: loginItem.registered) { [loginItem] in
            loginItem.setRegistered(!loginItem.registered)
        })
        if loginItem.status == .requiresApproval {
            menu.addItem(command("Approve in Login Items…", action: SMAppService.openSystemSettingsLoginItems))
        }
        if let error = loginItem.errorMessage {
            menu.addItem(information(error))
        }
        menu.addItem(.separator())
        menu.addItem(command("Quit Tapo My Mac", keyEquivalent: "q", action: quit))
    }

    func updateCameraStates() {
        for item in menu.items {
            guard let camera = item.representedObject as? Camera else { continue }
            let state = watcher.states[camera.id] ?? CameraState()
            let detection = state.active.contains(.person) ? Detection.person : state.active.first
            let activity = state.active.count == 2 ? "Person and motion" : detection?.title
            let status = [activity, state.status, camera.muted ? "Muted" : nil].compactMap { $0 }.joined(separator: " · ")
            if #available(macOS 14.4, *) {
                if item.subtitle != status { item.subtitle = status }
            } else {
                let title = "\(camera.name) — \(status)"
                if item.title != title { item.title = title }
            }
            item.image = NSImage(systemSymbolName: detection?.symbol ?? "video", accessibilityDescription: nil)
            item.submenu?.item(withTag: Self.clipCommandTag)?.isEnabled = state.latest != nil
            if let rule = watcher.cameras.first(where: { $0.id == camera.id })?.lightRule {
                item.submenu?.item(withTag: Self.lightStatusTag)?.title = "Govee · " + watcher.lightStatus(rule)
            }
        }
    }

    private func cameraItem(_ camera: Camera) -> NSMenuItem {
        let item = NSMenuItem(title: camera.name, action: nil, keyEquivalent: "")
        item.representedObject = camera
        let submenu = NSMenu(title: camera.name)
        submenu.autoenablesItems = false
        submenu.addItem(command("Live View") { [showLive] in showLive(camera) })
        if camera.kind == .tapo {
            let clip = command("View Alert Clip") { [watcher, showClip] in
                if let alert = watcher.states[camera.id]?.latest { showClip(alert) }
            }
            clip.tag = Self.clipCommandTag
            submenu.addItem(clip)
        }
        if camera.lightRule != nil {
            let light = information("Govee")
            light.tag = Self.lightStatusTag
            submenu.addItem(light)
        }
        submenu.addItem(.separator())
        submenu.addItem(command("Mute Notifications", checked: camera.muted) { [watcher] in
            watcher.toggleMute(camera.id)
        })
        item.submenu = submenu
        return item
    }

    private func command(
        _ title: String,
        checked: Bool = false,
        keyEquivalent: String = "",
        action: @escaping () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runCommand(_:)), keyEquivalent: keyEquivalent)
        item.target = self
        item.representedObject = action
        item.state = checked ? .on : .off
        return item
    }

    private func information(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func runCommand(_ item: NSMenuItem) {
        (item.representedObject as? () -> Void)?()
    }
}
