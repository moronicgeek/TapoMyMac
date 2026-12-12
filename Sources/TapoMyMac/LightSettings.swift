import SwiftUI

struct LightSettings: View {
    @ObservedObject var watcher: Watcher
    let apply: (LightRule?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var enabled: Bool
    @State private var rule: LightRule
    @State private var feedback = ""
    @State private var checkID: UUID?
    @State private var scanID: UUID?
    @State private var devices: [DiscoveredStrip] = []

    init(rule: LightRule?, watcher: Watcher, apply: @escaping (LightRule?) -> Void) {
        self.watcher = watcher
        self.apply = apply
        _enabled = State(initialValue: rule != nil)
        _rule = State(initialValue: rule ?? LightRule())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Govee Light Alert").font(.title2.bold())
            Toggle("Enable for this camera", isOn: $enabled)
            if enabled {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                    GridRow {
                        Text("Trigger")
                        Picker("Trigger", selection: $rule.trigger) {
                            ForEach(Detection.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden()
                    }
                    GridRow {
                        Text("Govee strip")
                        HStack {
                            Button(scanID != nil ? "Scanning…" : "Scan for Strips", action: scan)
                                .disabled(scanID != nil || checkID != nil)
                            if scanID != nil { ProgressView().controlSize(.small) }
                        }
                    }
                    if !devices.isEmpty {
                        GridRow {
                            Text("Scan results")
                            Menu {
                                ForEach(devices) { strip in
                                    Button("\(strip.model) · \(strip.host)") { rule.select(strip) }
                                }
                            } label: {
                                Text(devices.first { $0.host == rule.host }?.model ?? "Choose a device (\(devices.count))")
                            }
                        }
                    }
                    GridRow {
                        Text("Strip IP address")
                        HStack {
                            TextField("192.168.1.50", text: Binding(get: { rule.host }, set: { value in
                                if value != rule.host {
                                    rule.deviceID = nil
                                    rule.host = value
                                }
                            }))
                                .textFieldStyle(.roundedBorder)
                            Button("Check", action: check).disabled(!rule.valid || checkID != nil || scanID != nil)
                        }
                    }
                    if rule.valid {
                        GridRow {
                            Text("Connection")
                            HStack {
                                Text(watcher.lightConnections[rule.key] == nil ? "Unchecked" : watcher.lightStatus(rule))
                                if let id = rule.deviceID {
                                    Text("ID …" + id.suffix(5)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    GridRow {
                        Text("Alert color")
                        ColorPicker("Alert color", selection: color, supportsOpacity: false).labelsHidden()
                    }
                    GridRow {
                        Text("Duration")
                        Stepper("\(rule.seconds) seconds", value: $rule.seconds, in: 1...120)
                    }
                }
                Toggle("Only alert when the strip is off", isOn: $rule.onlyWhenOff)
                Text("Enable LAN Control in Govee Home. Alerts can restore a solid color or white temperature. An interrupted animated scene must be reselected in Govee Home.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !feedback.isEmpty { Text(feedback).font(.callout).fixedSize(horizontal: false, vertical: true) }
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Done") {
                    apply(enabled ? rule : nil)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(enabled && !rule.valid)
            }
        }
        .padding(20).frame(width: 420)
        .onDisappear { scanID = nil; checkID = nil }
        .onChange(of: rule.host) { _, _ in
            checkID = nil
            feedback = ""
        }
        .onChange(of: watcher.cameras) { _, cameras in
            if let current = cameras.compactMap(\.lightRule).first(where: { $0.key == rule.key }) {
                rule.host = current.host
            }
        }
    }

    private var color: Binding<Color> {
        Binding(get: {
            Color(.sRGB, red: Double(rule.color.r) / 255, green: Double(rule.color.g) / 255,
                  blue: Double(rule.color.b) / 255, opacity: 1)
        }, set: { selection in
            guard let rgb = NSColor(selection).usingColorSpace(.sRGB) else { return }
            func byte(_ value: CGFloat) -> UInt8 { UInt8(clamping: Int((value * 255).rounded())) }
            rule.color = StripColor(r: byte(rgb.redComponent), g: byte(rgb.greenComponent), b: byte(rgb.blueComponent))
        })
    }

    private func scan() {
        let id = UUID()
        scanID = id
        devices = []
        feedback = ""
        watcher.lights.discover { result in
            guard scanID == id else { return }
            scanID = nil
            switch result {
            case .success(let found):
                devices = found
                if found.isEmpty {
                    feedback = "No devices replied. Enable LAN Control in Govee Home, connect the strip to this Mac’s network, and allow Tapo My Mac under Privacy & Security → Local Network."
                } else if let match = found.first(where: rule.matches) {
                    rule.select(match)
                } else if found.count == 1 && rule.host.isEmpty {
                    rule.select(found[0])
                }
            case .failure(let error):
                feedback = error.localizedDescription
            }
        }
    }

    private func check() {
        let id = UUID()
        checkID = id
        feedback = "Checking strip…"
        watcher.lights.check(rule) { result in
            guard checkID == id else { return }
            checkID = nil
            switch result {
            case .success(let (resolved, state)):
                rule = resolved
                feedback = state.onOff == 1 ? "Strip is on at \(state.brightness)%." : "Strip is off."
            case .failure(let error): feedback = error.localizedDescription
            }
        }
    }
}
