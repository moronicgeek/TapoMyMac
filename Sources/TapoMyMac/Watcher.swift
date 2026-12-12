import AppKit
import UserNotifications

@MainActor
final class Watcher: ObservableObject {
    @Published private(set) var cameras: [Camera] = []
    @Published private(set) var states: [UUID: CameraState] = [:]
    @Published private(set) var history: [CameraAlert] = []
    @Published private(set) var lightConnections: [String: Bool] = [:]
    @Published var globalMute = false { didSet { defaults.set(globalMute, forKey: "globalMute") } }
    @Published var motionAlerts = true { didSet { defaults.set(motionAlerts, forKey: "motionAlerts") } }
    @Published var personAlerts = true { didSet { defaults.set(personAlerts, forKey: "personAlerts") } }

    // Keep camera settings and alert history under their original domain.
    private let defaults: UserDefaults
    private lazy var notifications = UNUserNotificationCenter.current()
    private var workers: [UUID: CameraWorker] = [:]
    private var workerTokens: [UUID: UUID] = [:]
    private var refreshing = Set<UUID>()
    private var notificationIDs: [UUID: CameraAlert] = [:]
    private var observers: [NSObjectProtocol] = []
    private var rolloverTimer: Timer?
    private var sleeping = false
    let lights: MotionLights
    private var refreshingLights = false
    private var lightsStopped = false
    private var quitting = false
    var onStatusChange: (() -> Void)?
    var onStopped: (() -> Void)?

    init(defaults: UserDefaults = UserDefaults(suiteName: "com.tapomymac.app") ?? .standard,
         lights: MotionLights = MotionLights()) {
        self.lights = lights
        self.defaults = defaults
        cameras = read([Camera].self, key: "cameras") ?? []
        history = read([CameraAlert].self, key: "history") ?? []
        globalMute = defaults.bool(forKey: "globalMute")
        motionAlerts = defaults.object(forKey: "motionAlerts") as? Bool ?? true
        personAlerts = defaults.object(forKey: "personAlerts") as? Bool ?? true
        lights.onConnection = { [weak self] original, resolved, online in
            self?.updateLight(original, resolved: resolved, online: online)
        }
        pruneHistory()
    }

    func lightStatus(_ rule: LightRule) -> String {
        guard let online = lightConnections[rule.key] else { return "Checking…" }
        return online ? "Connected" : "Offline"
    }

    private func updateLight(_ original: LightRule, resolved: LightRule, online: Bool) {
        guard !sleeping, !quitting else { return }
        if lightConnections[original.key] != online { lightConnections[original.key] = online }
        if lightConnections[resolved.key] != online { lightConnections[resolved.key] = online }
        var changed = false
        for index in cameras.indices {
            guard var rule = cameras[index].lightRule,
                  rule.key == original.key || rule.key == resolved.key else { continue }
            guard online, rule.host != resolved.host || rule.deviceID != resolved.deviceID else { continue }
            rule.host = resolved.host
            rule.deviceID = resolved.deviceID
            cameras[index].lightRule = rule
            changed = true
        }
        if changed { persist(cameras, key: "cameras") }
        onStatusChange?()
    }

    func refreshLights(scan: Bool = false) {
        guard !sleeping, !quitting, scan || !refreshingLights else { return }
        let rules = cameras.compactMap(\.lightRule)
        guard !rules.isEmpty else { return }
        refreshingLights = true
        lights.refresh(rules, scan: scan) { [weak self] in self?.refreshingLights = false }
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.sleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.wake() }
            },
        ]
        rolloverTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pruneHistory()
                self?.refreshLights()
            }
        }
        refreshLights(scan: true)
        cameras.forEach { connect($0.id) }
    }

    func requestNotificationPermission() {
        notifications.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func sendTestNotification() {
        notifications.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            Task { @MainActor in
                guard let self, granted else { return }
                let content = UNMutableNotificationContent()
                content.title = "Tapo My Mac"
                content.body = "This is a test notification."
                let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                try? await self.notifications.add(request)
            }
        }
    }

    func save(_ camera: Camera, credentials: Credentials) throws {
        try Keychain.save(credentials, for: camera.id)
        if let index = cameras.firstIndex(where: { $0.id == camera.id }) {
            var updated = camera
            updated.muted = cameras[index].muted
            cameras[index] = updated
        } else {
            cameras.append(camera)
        }
        persist(cameras, key: "cameras")
        if camera.lightRule != nil { refreshLights(scan: true) }
        setState(CameraState(status: sleeping ? "Mac asleep" : "Connecting…"), camera.id)
        if let worker = workers[camera.id] {
            refreshing.insert(camera.id)
            worker.stop()
        } else {
            connect(camera.id)
        }
        requestNotificationPermission()
    }

    func remove(_ id: UUID) throws {
        try Keychain.remove(id)
        cameras.removeAll { $0.id == id }
        persist(cameras, key: "cameras")
        workers[id]?.stop()
        refreshing.remove(id)
        states[id] = nil
        onStatusChange?()
    }

    func toggleMute(_ id: UUID) {
        guard let index = cameras.firstIndex(where: { $0.id == id }) else { return }
        cameras[index].muted.toggle()
        persist(cameras, key: "cameras")
    }

    func alert(for id: UUID) -> CameraAlert? {
        pruneHistory()
        return notificationIDs[id] ?? history.first { $0.id == id }
    }

    func pruneHistory() {
        let today = Date()
        let todaysAlerts = history.filter { Calendar.current.isDate($0.time, inSameDayAs: today) }
        if todaysAlerts.count != history.count {
            history = todaysAlerts
            persist(history, key: "history")
        }
        notificationIDs = notificationIDs.filter { Calendar.current.isDate($0.value.time, inSameDayAs: today) }
    }

    func stopAll() -> Bool {
        quitting = true
        rolloverTimer?.invalidate()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workers.values.forEach { $0.stop() }
        lights.finish { [weak self] in
            guard let self else { return }
            self.lightsStopped = true
            if self.workers.isEmpty { self.onStopped?() }
        }
        return false
    }

    private func connect(_ id: UUID) {
        guard !sleeping, !quitting, workers[id] == nil,
              let camera = cameras.first(where: { $0.id == id }) else { return }
        let token = UUID()
        workerTokens[id] = token
        var state = states[id] ?? CameraState()
        state.status = "Connecting…"
        state.active = []
        setState(state, id)
        do {
            let credentials = try Keychain.read(id)
            workers[id] = try CameraWorker(action: "watch", camera: camera, credentials: credentials) { [weak self] message in
                guard let self, self.workerTokens[id] == token,
                      !self.sleeping, !self.quitting, !self.refreshing.contains(id) else { return }
                self.handle(message, cameraID: id)
            } onExit: { [weak self] in
                self?.workerExited(id, token: token)
            }
        } catch {
            workerTokens[id] = nil
            states[id]?.status = error.localizedDescription
            onStatusChange?()
        }
    }

    private func workerExited(_ id: UUID, token: UUID) {
        guard workerTokens[id] == token else { return }
        workerTokens[id] = nil
        workers[id] = nil
        if quitting {
            if workers.isEmpty && lightsStopped { onStopped?() }
            return
        }
        guard cameras.contains(where: { $0.id == id }) else { return }
        if refreshing.remove(id) != nil {
            connect(id)
        } else if !sleeping, states[id]?.status != "Camera helper dependencies are missing. Run the setup script." {
            states[id]?.status = "Reconnecting…"
            states[id]?.active = []
            onStatusChange?()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.connect(id)
            }
        }
    }

    private func sleep() {
        sleeping = true
        lightConnections.removeAll()
        lights.finish()
        for camera in cameras {
            states[camera.id]?.status = "Mac asleep"
            states[camera.id]?.active = []
            workers[camera.id]?.stop()
        }
        onStatusChange?()
    }

    private func wake() {
        sleeping = false
        refreshLights(scan: true)
        pruneHistory()
        for camera in cameras {
            if workers[camera.id] != nil {
                refreshing.insert(camera.id)
            } else {
                connect(camera.id)
            }
        }
    }

    func handle(_ message: HelperMessage, cameraID: UUID) {
        guard let camera = cameras.first(where: { $0.id == cameraID }) else { return }
        var state = states[cameraID] ?? CameraState()
        if message.kind == "status" || message.kind == "error" {
            state.status = message.message ?? "Camera unavailable"
            if state.status != "Connected" { state.active = [] }
            setState(state, cameraID)
            return
        }

        guard message.kind == "event", let detection = message.detection, let active = message.active else { return }
        let source = camera.hasDualLens && detection == .person ? message.source : nil
        if state.record(detection, active: active, source: source, personSources: message.personSources) {
            let raw = message.timestamp ?? Date().timeIntervalSince1970
            let normalized = raw + (message.timestamp == nil ? 0 : message.clockOffset ?? 0)
            let alert = CameraAlert(
                cameraID: cameraID, cameraName: camera.name, detection: detection,
                time: Date(timeIntervalSince1970: normalized),
                cameraTime: Date(timeIntervalSince1970: raw), source: source
            )
            state.alerts[detection] = alert
            saveToHistory(alert)
            if let rule = camera.lightRule, detection == rule.trigger { lights.trigger(rule) }
            let enabled = detection == .motion ? motionAlerts : personAlerts
            if enabled && !globalMute && !camera.muted { post(alert) }
        }
        setState(state, cameraID)
    }

    private func saveToHistory(_ alert: CameraAlert) {
        guard Calendar.current.isDateInToday(alert.time) else { return }
        pruneHistory()
        history.insert(alert, at: 0)
        history.sort { $0.time > $1.time }
        persist(history, key: "history")
    }

    private func post(_ alert: CameraAlert) {
        let content = UNMutableNotificationContent()
        content.title = alert.cameraName
        content.body = alert.detectionTitle
        content.sound = .default
        var userInfo: [String: Any] = ["alertID": alert.id.uuidString]
        userInfo["alert"] = try? JSONEncoder().encode(alert)
        content.userInfo = userInfo
        notificationIDs[alert.id] = alert
        let request = UNNotificationRequest(identifier: alert.id.uuidString, content: content, trigger: nil)
        notifications.add(request) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.notificationIDs[alert.id] = nil }
        }
    }

    private func setState(_ state: CameraState, _ id: UUID) {
        states[id] = state
        onStatusChange?()
    }

    private func read<T: Decodable>(_ type: T.Type, key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func persist<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
