import AppKit
import SwiftUI
import UserNotifications

@main
struct TapoMyMacApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSWindowDelegate {
    private var watcher: Watcher!
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var iconTimer: Timer?
    private var camerasWindow: NSWindow?
    private var historyWindow: NSWindow?
    private var videoWindow: NSWindow?
    private var dashboardWindow: NSWindow?
    private let playback = Playback()
    private let dashboard = CameraDashboard()
    private let loginItem = LaunchAtLogin()

    func applicationDidFinishLaunching(_ notification: Notification) {
        watcher = Watcher()
        UNUserNotificationCenter.current().delegate = self
        Playback.cleanStaleClips()

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggleMenu)
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = NSHostingController(rootView: MenuPanel(
            watcher: watcher,
            loginItem: loginItem,
            showCameras: { [weak self] in self?.showCameras() },
            showDashboard: { [weak self] in self?.showDashboard() },
            showHistory: { [weak self] in self?.showHistory() },
            showLive: { [weak self] in self?.showLive($0) },
            showClip: { [weak self] in self?.showClip($0) },
            quit: { NSApp.terminate(nil) }
        ))

        watcher.onStatusChange = { [weak self] in self?.updateIcon() }
        watcher.onStopped = { NSApp.reply(toApplicationShouldTerminate: true) }
        watcher.start()
        updateIcon()
        if CommandLine.arguments.contains("--test-notification") {
            watcher.sendTestNotification()
        } else if !watcher.cameras.isEmpty {
            watcher.requestNotificationPermission()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        iconTimer?.invalidate()
        playback.stop()
        dashboard.stop()
        return watcher.stopAll() ? .terminateNow : .terminateLater
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === videoWindow {
            playback.stop()
            videoWindow = nil
        } else if window === dashboardWindow {
            dashboard.stop()
            dashboardWindow = nil
        }
    }

    @objc private func toggleMenu() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            loginItem.refresh()
            if let controller = popover.contentViewController as? NSHostingController<MenuPanel> {
                let availableHeight = button.window?.screen?.visibleFrame.height ?? 700
                popover.contentSize = controller.sizeThatFits(
                    in: NSSize(width: MenuPanel.width, height: availableHeight)
                )
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func updateIcon() {
        let now = Date()
        var nextExpiry: Date?
        let active = watcher.cameras.compactMap { camera -> (String, Set<Detection>, Bool)? in
            guard let state = watcher.states[camera.id] else { return nil }
            let activity = state.iconActivity(at: now)
            if let expiry = activity.expiresAt {
                nextExpiry = min(nextExpiry ?? expiry, expiry)
            }
            guard !activity.detections.isEmpty else { return nil }
            return (camera.name, activity.detections, state.active.isEmpty)
        }
        let person = active.contains { $0.1.contains(.person) }
        let detection: Detection? = person ? .person : (active.isEmpty ? nil : .motion)
        let tooltip: String
        if active.isEmpty {
            tooltip = "Tapo My Mac"
        } else {
            tooltip = active.map { name, detections, recent in
                let types = detections.count == 2 ? "Person and motion" :
                    (detections.contains(.person) ? "Person detected" : "Motion detected")
                return recent ? "\(name) — Recent activity (\(types))" : "\(name) — \(types)"
            }.joined(separator: "\n")
        }
        item.button?.image = statusIcon(detection)
        item.button?.setAccessibilityLabel(tooltip)
        item.button?.toolTip = tooltip
        iconTimer?.invalidate()
        iconTimer = nil
        if let nextExpiry {
            let timer = Timer(timeInterval: max(0.01, nextExpiry.timeIntervalSinceNow), repeats: false) { [weak self] _ in
                Task { @MainActor in self?.updateIcon() }
            }
            RunLoop.main.add(timer, forMode: .common)
            iconTimer = timer
        }
    }

    private func showCameras() {
        if camerasWindow == nil {
            camerasWindow = makeWindow("Tapo My Mac — Cameras", content: CameraSettings(watcher: watcher))
        }
        present(camerasWindow)
    }

    private func showHistory() {
        watcher.pruneHistory()
        if historyWindow == nil {
            historyWindow = makeWindow("Tapo My Mac — Alert History", content: HistoryWindow(watcher: watcher) { [weak self] alert in
                self?.showClip(alert)
            })
        }
        present(historyWindow)
    }

    private func showLive(_ camera: Camera) {
        dashboardWindow?.close()
        showVideo("\(camera.name) — Live View")
        playback.open(camera: camera, alert: nil)
    }

    private func showDashboard() {
        if playback.liveCamera != nil { videoWindow?.close() }
        if dashboardWindow == nil {
            let content = CameraDashboardWindow(
                watcher: watcher, dashboard: dashboard,
                showCameras: { [weak self] in self?.showCameras() },
                showLive: { [weak self] in self?.showLive($0) }
            )
            let window = makeWindow("Tapo My Mac — All Cameras", content: content)
            window.setContentSize(NSSize(width: 850, height: 560))
            window.center()
            dashboardWindow = window
        }
        dashboard.update(watcher.cameras)
        present(dashboardWindow)
    }

    private func showClip(_ alert: CameraAlert) {
        guard let camera = watcher.cameras.first(where: { $0.id == alert.cameraID }) else {
            let message = NSAlert()
            message.messageText = "Camera unavailable"
            message.informativeText = "The camera associated with this alert is no longer configured."
            popover.performClose(nil)
            NSApp.activate(ignoringOtherApps: true)
            message.runModal()
            return
        }
        if camera.kind == .onvif {
            showLive(camera)
            return
        }
        showVideo("\(alert.cameraName) — \(alert.detection.title)")
        playback.open(camera: camera, alert: alert)
    }

    private func showVideo(_ title: String) {
        if videoWindow == nil {
            videoWindow = makeWindow(title, content: PlaybackWindow(playback: playback))
        }
        videoWindow?.title = title
        present(videoWindow)
    }

    private func makeWindow<Content: View>(_ title: String, content: Content) -> NSWindow {
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    private func present(_ window: NSWindow?) {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let identifier = (info["alertID"] as? String).flatMap(UUID.init(uuidString:))
        let encoded = info["alert"] as? Data
        Task { @MainActor in
            defer { completionHandler() }
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
            if let alert = identifier.flatMap({ watcher.alert(for: $0) }) ??
                encoded.flatMap({ try? JSONDecoder().decode(CameraAlert.self, from: $0) }) {
                showClip(alert)
            }
        }
    }

    private func statusIcon(_ detection: Detection?) -> NSImage {
        let size = NSSize(width: 19, height: 19)
        let color: NSColor
        switch detection {
        case .motion: color = NSColor(srgbRed: 0.83, green: 0.57, blue: 0.0, alpha: 1)
        case .person: color = .systemRed
        case nil: color = .black
        }
        let image = NSImage(size: size, flipped: false) { _ in
            color.set()
            let path = NSBezierPath()
            path.lineWidth = 1.55
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            for (x, y, dx, dy) in [(2.0, 2.0, 1.0, 1.0), (17, 2, -1, 1), (2, 17, 1, -1), (17, 17, -1, -1)] {
                path.move(to: NSPoint(x: x, y: y + dy * 4))
                path.line(to: NSPoint(x: x, y: y + dy))
                path.curve(
                    to: NSPoint(x: x + dx, y: y),
                    controlPoint1: NSPoint(x: x, y: y),
                    controlPoint2: NSPoint(x: x, y: y)
                )
                path.line(to: NSPoint(x: x + dx * 4, y: y))
            }
            path.stroke()
            switch detection {
            case .person:
                NSBezierPath(ovalIn: NSRect(x: 7.9, y: 10.5, width: 3.2, height: 3.2)).fill()
                let shoulders = NSBezierPath()
                shoulders.move(to: NSPoint(x: 5.9, y: 5.7))
                shoulders.curve(to: NSPoint(x: 13.1, y: 5.7),
                                controlPoint1: NSPoint(x: 6.3, y: 11),
                                controlPoint2: NSPoint(x: 12.7, y: 11))
                shoulders.close()
                shoulders.fill()
            case .motion:
                NSBezierPath(ovalIn: NSRect(x: 10.3, y: 8, width: 3, height: 3)).fill()
                let strokes = NSBezierPath()
                strokes.lineCapStyle = .round
                strokes.lineWidth = 1.2
                for y in [8.7, 10.3] {
                    strokes.move(to: NSPoint(x: 5.8, y: y))
                    strokes.line(to: NSPoint(x: 9, y: y))
                }
                strokes.stroke()
            case nil:
                let camera = NSBezierPath(roundedRect: NSRect(x: 5.5, y: 7, width: 8, height: 5), xRadius: 1.4, yRadius: 1.4)
                let lens = NSBezierPath(ovalIn: NSRect(x: 10.5, y: 8.5, width: 2, height: 2))
                camera.append(lens)
                camera.windingRule = .evenOdd
                let transform = AffineTransform(translationByX: -9.5, byY: -9.5)
                camera.transform(using: transform)
                camera.transform(using: AffineTransform(rotationByDegrees: -16))
                camera.transform(using: AffineTransform(translationByX: 9.5, byY: 9.5))
                camera.fill()
            }
            return true
        }
        image.isTemplate = detection == nil
        return image
    }
}
