import Darwin
import Network
import SwiftUI

extension Detection {
    var tint: Color { self == .person ? .red : Color(red: 0.72, green: 0.49, blue: 0) }
}

struct CameraSettings: View {
    private struct DiscoveredCamera: Identifiable {
        let host: String
        let port: Int
        let name: String
        let kind: Camera.Kind
        let dualLens: Bool?
        var id: String { "\(host):\(port)" }
    }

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
    @State private var showingScan = false
    @State private var showingLightSettings = false
    @State private var showingPhoneSharing = false
    @State private var scanWorker: CameraWorker?
    @State private var scanToken: UUID?
    @State private var scanMessage = ""
    @State private var discovered: [DiscoveredCamera] = []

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
                sidebarRow("Scan for Cameras…", systemImage: "dot.radiowaves.left.and.right", selected: false) {
                    showingScan = true
                    scanNetwork()
                }
                .padding(.horizontal, 7)
                sidebarRow("Share to Android…", systemImage: "iphone.and.arrow.forward", selected: false) {
                    showingPhoneSharing = true
                }
                .padding(.horizontal, 7)
                .disabled(watcher.cameras.isEmpty)
            }
            .padding(.vertical, 14)
            .frame(minWidth: 170, idealWidth: 190, maxWidth: 240, maxHeight: .infinity)
            .background(.regularMaterial)

            VStack(alignment: .leading, spacing: 16) {
                Text(selected == nil ? "Add Camera" : "Edit Camera").font(.title2.bold())
                Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 12) {
                    GridRow {
                        Text("Camera Type")
                        Picker("Camera Type", selection: cameraKind) {
                            ForEach(Camera.Kind.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                    }
                    GridRow { Text("Camera Name"); TextField("Front Door", text: $draft.name) }
                    GridRow { Text("IP Address"); TextField("Camera IP address", text: $draft.host) }
                    GridRow {
                        Text(draft.kind == .ezviz ? "RTSP Port" : "ONVIF Port")
                        TextField(String(draft.kind.defaultPort), text: $port)
                    }
                    GridRow { Text("Camera Account Username"); TextField("Enter username", text: $credentials.username) }
                    GridRow { Text("Camera Account Password"); SecureField("Enter password", text: $credentials.password) }
                    if draft.kind == .tapo {
                        GridRow {
                            Text("Lenses")
                            Toggle("C575D dual lens", isOn: Binding(
                                get: { draft.hasDualLens }, set: { draft.dualLens = $0 }
                            ))
                        }
                        GridRow {
                            Text("TP-Link Sign-In Password")
                            SecureField("Optional for SD-card playback", text: $credentials.playbackPassword)
                        }
                    }
                }
                .textFieldStyle(.roundedBorder)
                Text("Passwords are stored in Keychain.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Govee Light Alert…") { showingLightSettings = true }
                    if let rule = draft.lightRule {
                        Text(rule.trigger.title).foregroundStyle(.secondary)
                        if watcher.lightConnections[rule.key] != nil {
                            Text(watcher.lightStatus(rule)).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Off").foregroundStyle(.secondary)
                    }
                }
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
        .sheet(isPresented: $showingScan, onDismiss: cancelScan) { scanSheet }
        .onChange(of: watcher.cameras.first { $0.id == selected }?.lightRule) { old, new in
            guard let old, let new, draft.lightRule?.key == old.key else { return }
            draft.lightRule?.host = new.host
            draft.lightRule?.deviceID = new.deviceID
        }
        .sheet(isPresented: $showingLightSettings) {
            LightSettings(rule: draft.lightRule, watcher: watcher) { draft.lightRule = $0 }
        }
        .sheet(isPresented: $showingPhoneSharing) { PhoneSharingSheet(cameras: watcher.cameras) }
        .onDisappear {
            cancelTest()
            cancelScan()
        }
    }

    private var scanSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Scan for Cameras").font(.title2.bold())
            if !discovered.isEmpty {
                List(discovered.sorted { $0.host.localizedStandardCompare($1.host) == .orderedAscending }) { camera in
                    let saved = watcher.cameras.first { $0.host == camera.host && $0.port == camera.port }
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(saved?.name ?? camera.name).font(.headline)
                            Text("\(camera.host):\(String(camera.port))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(saved == nil ? "Use Camera" : "Edit") {
                            select(saved)
                            if saved == nil {
                                draft.name = camera.name
                                draft.host = camera.host
                                draft.kind = camera.kind
                                port = String(camera.port)
                            }
                            if camera.dualLens == true, draft.dualLens == nil {
                                draft.dualLens = true
                            }
                            showingScan = false
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 130, idealHeight: 170, maxHeight: 280)
            }
            if !scanMessage.isEmpty {
                HStack(spacing: 8) {
                    if scanToken != nil { ProgressView().controlSize(.small) }
                    Text(scanMessage).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Scan Again", action: scanNetwork).disabled(scanToken != nil)
                Spacer()
                Button("Done") { showingScan = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 435)
    }

    private func scanNetwork() {
        cancelScan()
        let token = UUID()
        scanToken = token
        scanMessage = "Looking for cameras on your network…"
        discovered = []
        do {
            scanWorker = try CameraWorker(action: "discover") { message in
                guard scanToken == token else { return }
                switch message.kind {
                case "camera":
                    guard let host = message.host, let port = message.port,
                          let name = message.name, IPv4Address(host) != nil,
                          (1...65535).contains(port) else { return }
                    if !discovered.contains(where: { $0.host == host && $0.port == port }) {
                        discovered.append(DiscoveredCamera(host: host, port: port, name: name,
                                                           kind: message.cameraKind ?? .tapo,
                                                           dualLens: message.dualLens))
                    }
                case "discoveryComplete":
                    scanMessage = discovered.isEmpty ? "No cameras replied. Check Local Network permission or enter the address manually." : ""
                case "error":
                    scanMessage = message.message ?? "The camera scan failed."
                default:
                    break
                }
            } onExit: {
                guard scanToken == token else { return }
                scanToken = nil
                scanWorker = nil
                if scanMessage == "Looking for cameras on your network…" {
                    scanMessage = "The camera scan didn’t finish. Try again."
                }
            }
        } catch {
            scanToken = nil
            scanMessage = error.localizedDescription
        }
    }

    private func cancelScan() {
        scanToken = nil
        scanWorker?.stop()
        scanWorker = nil
    }

    private var valid: Bool {
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedName.isEmpty && IPv4Address(host) != nil &&
            Int(port).map { (1...65535).contains($0) } == true &&
            !credentials.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !credentials.password.isEmpty
    }

    private var cameraKind: Binding<Camera.Kind> {
        Binding(get: { draft.kind }, set: { kind in
            if port == String(draft.kind.defaultPort) { port = String(kind.defaultPort) }
            draft.kind = kind
        })
    }

    private var configuredCamera: Camera {
        var camera = draft
        camera.name = camera.name.trimmingCharacters(in: .whitespacesAndNewlines)
        camera.host = camera.host.trimmingCharacters(in: .whitespacesAndNewlines)
        camera.port = Int(port) ?? camera.kind.defaultPort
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
                    testCameraService(camera, account: account, token: token)
                case .waiting where probe.currentPath?.unsatisfiedReason == .localNetworkDenied:
                    feedback = "Allow Tapo My Mac in System Settings → Privacy & Security → Local Network."
                case .failed:
                    if camera.kind == .ezviz {
                        networkProbe = nil
                        probe.cancel()
                        testCameraService(camera, account: account, token: token)
                    } else {
                        feedback = "Could not reach this camera address and port."
                        cancelTest()
                    }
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
                if camera.kind == .ezviz {
                    networkProbe = nil
                    probe.cancel()
                    testCameraService(camera, account: account, token: token)
                    return
                }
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

    private func testCameraService(_ camera: Camera, account: Credentials, token: UUID) {
        let testingMessage = camera.kind == .ezviz ? "Testing RTSP stream…" : "Testing ONVIF connection…"
        feedback = testingMessage
        do {
            test = try CameraWorker(action: "test", camera: camera, credentials: account) { message in
                guard testToken == token else { return }
                if let detail = message.message {
                    switch message.kind {
                    case "ptzStatus", "eventStatus": feedback += "\n" + detail
                    default: feedback = detail
                    }
                }
            } onExit: {
                guard testToken == token else { return }
                test = nil
                testToken = nil
                if feedback == testingMessage { feedback = "No response from the camera." }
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
                Text("No detections today.").foregroundStyle(.secondary)
                Spacer()
            } else {
                Table(watcher.history) {
                    TableColumn("Time") { alert in Text(alert.time, style: .time) }
                        .width(min: 80, ideal: 90)
                    TableColumn("Camera", value: \.cameraName)
                        .width(min: 115, ideal: 140)
                    TableColumn("Detection") { alert in
                        Label(alert.detectionTitle, systemImage: alert.detection.symbol)
                            .foregroundStyle(alert.detection.tint)
                    }.width(min: 145, ideal: 220)
                    TableColumn("Recording") { alert in
                        if let camera = watcher.cameras.first(where: { $0.id == alert.cameraID }), camera.kind == .tapo {
                            Button("View Clip") { showClip(alert) }
                        } else {
                            Text("Unavailable").foregroundStyle(.secondary)
                        }
                    }.width(min: 95, ideal: 100)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 510, minHeight: 285)
    }
}
