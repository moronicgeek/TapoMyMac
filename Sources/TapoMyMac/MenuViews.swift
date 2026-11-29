import Darwin
import Network
import SwiftUI

extension Detection {
    var tint: Color { self == .person ? .red : Color(red: 0.72, green: 0.49, blue: 0) }
}

struct MenuPanel: View {
    @ObservedObject var watcher: Watcher
    let showCameras: () -> Void
    let showHistory: () -> Void
    let showLive: (Camera) -> Void
    let showClip: (CameraAlert) -> Void
    let quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Tapo My Mac").font(.headline)
            Divider()
            Toggle("Mute All Notifications", isOn: $watcher.globalMute)
            Divider()
            Text("Cameras").font(.caption).foregroundStyle(.secondary)
            if watcher.cameras.isEmpty {
                Text("Add a camera to start watching.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(watcher.cameras) { camera in
                            cameraRow(camera, state: watcher.states[camera.id] ?? CameraState())
                        }
                    }
                }.frame(maxHeight: min(CGFloat(watcher.cameras.count) * 46, 240))
            }
            Divider()
            Toggle("Motion Notifications", isOn: $watcher.motionAlerts)
            Toggle("Person Notifications", isOn: $watcher.personAlerts)
            Divider()
            menuButton("Alert History…", action: showHistory)
            menuButton("Manage Cameras…", action: showCameras)
            menuButton("Quit Tapo My Mac", action: quit)
        }
        .toggleStyle(.checkbox)
        .padding(14)
        .frame(width: 354, alignment: .leading)
    }

    private func cameraRow(_ camera: Camera, state: CameraState) -> some View {
        let detection = state.active.contains(.person) ? Detection.person : state.active.first
        let activity = state.active.count == 2 ? "Person and motion" : detection?.title
        let title = HStack(spacing: 8) {
            Image(systemName: detection?.symbol ?? "video")
                .foregroundStyle(detection?.tint ?? Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading) {
                Text(camera.name).lineLimit(1)
                Text([activity, state.status].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        return HStack {
            if let alert = state.latest, !state.active.isEmpty {
                Button { showClip(alert) } label: { title }
                    .buttonStyle(.plain)
                    .help("View \(camera.name) alert recording")
            } else {
                title
            }
            Button { showLive(camera) } label: {
                Image(systemName: "play.rectangle")
            }
            .accessibilityLabel("Live View")
            .help("Live View")
            Button { watcher.toggleMute(camera.id) } label: {
                Image(systemName: camera.muted ? "bell.slash" : "bell")
            }
            .accessibilityLabel(camera.muted ? "Unmute \(camera.name)" : "Mute \(camera.name)")
            .help(camera.muted ? "Unmute notifications" : "Mute notifications")
        }.help(state.status)
    }

    private func menuButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct CameraSettings: View {
    @ObservedObject var watcher: Watcher
    @State private var draft = Camera()
    @State private var credentials = Credentials()
    @State private var selected: UUID?
    @State private var port = "2020"
    @State private var feedback = ""
    @State private var networkProbe: NWConnection?
    @State private var test: CameraWorker?
    @State private var testToken: UUID?
    @State private var confirmingRemoval = false

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Cameras").font(.headline).padding(.horizontal, 12)
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(watcher.cameras) { camera in
                            sidebarRow(camera.name, systemImage: "video", selected: camera.id == selected,
                                       status: watcher.states[camera.id]?.status) { select(camera) }
                        }
                    }.padding(.horizontal, 7)
                }
                sidebarRow("Add Camera", systemImage: "plus", selected: selected == nil) { select(nil) }
                    .padding(.horizontal, 7)
            }
            .padding(.vertical, 14)
            .frame(minWidth: 170, idealWidth: 190, maxWidth: 240, maxHeight: .infinity)
            .background(.regularMaterial)

            VStack(alignment: .leading, spacing: 16) {
                Text(selected == nil ? "Add Camera" : "Edit Camera").font(.title2.bold())
                Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 12) {
                    GridRow { Text("Camera Name"); TextField("Front Door", text: $draft.name) }
                    GridRow { Text("IP Address"); TextField("Camera IP address", text: $draft.host) }
                    GridRow { Text("ONVIF Port"); TextField("2020", text: $port) }
                    GridRow { Text("Camera Account Username"); TextField("Enter username", text: $credentials.username) }
                    GridRow { Text("Camera Account Password"); SecureField("Enter password", text: $credentials.password) }
                    GridRow {
                        Text("TP-Link Sign-In Password")
                        SecureField("Optional for SD-card playback", text: $credentials.playbackPassword)
                    }
                }
                .textFieldStyle(.roundedBorder)
                Text("Passwords are stored in Keychain.").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if !feedback.isEmpty {
                    Text(feedback).font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    if selected != nil {
                        Button("Remove Camera", role: .destructive) { confirmingRemoval = true }
                    }
                    Spacer()
                    Button("Test Connection", action: testConnection).disabled(!valid || testToken != nil)
                    Button(selected == nil ? "Add Camera" : "Save Changes", action: save)
                        .disabled(!valid || testToken != nil)
                        .keyboardShortcut(.defaultAction)
                }
            }.padding(22)
        }
        .frame(minWidth: 680, minHeight: 390)
        .confirmationDialog("Remove this camera?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove Camera", role: .destructive) {
                guard let selected else { return }
                do {
                    try watcher.remove(selected)
                    select(nil)
                } catch {
                    feedback = error.localizedDescription
                }
            }
        }
        .onDisappear { cancelTest() }
    }

    private var valid: Bool {
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedName.isEmpty && IPv4Address(host) != nil &&
            Int(port).map { (1...65535).contains($0) } == true &&
            !credentials.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !credentials.password.isEmpty
    }

    private var configuredCamera: Camera {
        var camera = draft
        camera.name = camera.name.trimmingCharacters(in: .whitespacesAndNewlines)
        camera.host = camera.host.trimmingCharacters(in: .whitespacesAndNewlines)
        camera.port = Int(port) ?? 2020
        return camera
    }

    private func sidebarRow(
        _ name: String, systemImage: String, selected: Bool, status: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: systemImage).foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading) {
                    Text(name).lineLimit(1)
                    if let status {
                        Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(7)
            .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func select(_ camera: Camera?) {
        cancelTest()
        selected = camera?.id
        draft = camera ?? Camera()
        port = String(draft.port)
        feedback = ""
        credentials = Credentials()
        if let camera {
            do { credentials = try Keychain.read(camera.id) }
            catch { feedback = "Could not read the saved credentials. Enter them again to save." }
        }
    }

    private func save() {
        guard valid else { return }
        do {
            let camera = configuredCamera
            try watcher.save(camera, credentials: credentials)
            select(camera)
            feedback = "Camera saved."
        } catch {
            feedback = error.localizedDescription
        }
    }

    private func cancelTest() {
        testToken = nil
        networkProbe?.cancel()
        networkProbe = nil
        test?.stop()
        test = nil
    }

    private func testConnection() {
        guard valid else { return }
        let camera = configuredCamera
        let account = credentials
        guard let port = NWEndpoint.Port(rawValue: UInt16(camera.port)) else { return }
        let token = UUID()
        testToken = token
        feedback = "Checking local network access…"
        requestLocalNetworkPrompt(camera)
        let probe = NWConnection(host: NWEndpoint.Host(camera.host), port: port, using: .tcp)
        networkProbe = probe
        probe.stateUpdateHandler = { [weak probe] state in
            Task { @MainActor in
                guard testToken == token, networkProbe != nil, let probe else { return }
                switch state {
                case .ready:
                    networkProbe = nil
                    probe.cancel()
                    testONVIF(camera, account: account, token: token)
                case .waiting where probe.currentPath?.unsatisfiedReason == .localNetworkDenied:
                    feedback = "Allow Tapo My Mac in System Settings → Privacy & Security → Local Network."
                case .failed:
                    feedback = "Could not reach this camera address and port."
                    cancelTest()
                default:
                    break
                }
            }
        }
        probe.start(queue: .global(qos: .userInitiated))
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(20))
            guard testToken == token, networkProbe != nil else { return }
            if feedback == "Checking local network access…" {
                feedback = "No response from the camera address and port."
            }
            cancelTest()
        }
    }

    private func requestLocalNetworkPrompt(_ camera: Camera) {
        // Connecting a datagram socket sends no packet and lets macOS request access.
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return }
        defer { Darwin.close(socket) }
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = UInt16(camera.port).bigEndian
        guard inet_pton(AF_INET, camera.host, &destination.sin_addr) == 1 else { return }
        withUnsafePointer(to: &destination) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                _ = Darwin.connect(socket, address, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func testONVIF(_ camera: Camera, account: Credentials, token: UUID) {
        feedback = "Testing ONVIF connection…"
        do {
            test = try CameraWorker(action: "test", camera: camera, credentials: account) { message in
                guard testToken == token else { return }
                if let message = message.message { feedback = message }
            } onExit: {
                guard testToken == token else { return }
                test = nil
                testToken = nil
                if feedback == "Testing ONVIF connection…" { feedback = "No response from the camera." }
            }
        } catch {
            feedback = error.localizedDescription
            testToken = nil
        }
    }
}

struct HistoryWindow: View {
    @ObservedObject var watcher: Watcher
    let showClip: (CameraAlert) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Today").font(.title2.bold())
            if watcher.history.isEmpty {
                Text("No notifications today.").foregroundStyle(.secondary)
                Spacer()
            } else {
                Table(watcher.history) {
                    TableColumn("Time") { alert in Text(alert.time, style: .time) }
                        .width(min: 80, ideal: 90)
                    TableColumn("Camera", value: \.cameraName)
                        .width(min: 115, ideal: 140)
                    TableColumn("Detection") { alert in
                        Label(alert.detection.title, systemImage: alert.detection.symbol)
                            .foregroundStyle(alert.detection.tint)
                    }.width(min: 125, ideal: 155)
                    TableColumn("Recording") { alert in
                        Button("View Clip") { showClip(alert) }
                    }.width(min: 95, ideal: 100)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 510, minHeight: 285)
    }
}
