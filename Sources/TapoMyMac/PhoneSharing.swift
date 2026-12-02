import AppKit
import CryptoKit
import Network
import SwiftUI

struct PhoneConfiguration: Encodable {
    struct Entry: Encodable {
        let camera: Camera
        let credentials: Credentials
    }

    let version = 1
    let cameras: [Entry]
}

enum PhonePairing {
    static let serviceType = "_tapomymac._tcp"
    static let maximumPayload = 512 * 1024
    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")

    static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func makeCode() -> String {
        String(randomBytes(20).map { alphabet[Int($0 & 31)] })
    }

    static func key(_ purpose: String, code: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data("TapoMyMac sync v1 \(purpose):\(code)".utf8)))
    }

    static func frame(for payload: Data, code: String, challenge: Data, proof: Data) throws -> Data? {
        guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: challenge,
                                                     using: key("proof", code: code)) else { return nil }
        let box = try AES.GCM.seal(payload, using: key("configuration", code: code), authenticating: challenge)
        guard let encrypted = box.combined, encrypted.count <= maximumPayload else { return nil }
        var length = UInt32(encrypted.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(encrypted)
        return frame
    }
}

@MainActor
final class PhoneSharing: ObservableObject {
    @Published private(set) var code: String?
    @Published private(set) var message = ""
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var expiration: Task<Void, Never>?

    func start(cameras: [Camera]) {
        stop()
        do {
            let entries = try cameras.map {
                PhoneConfiguration.Entry(camera: $0, credentials: try Keychain.read($0.id))
            }
            let payload = try JSONEncoder().encode(PhoneConfiguration(cameras: entries))
            guard payload.count + 28 <= PhonePairing.maximumPayload else {
                message = "The camera list is too large to share."
                return
            }
            let code = PhonePairing.makeCode()
            let server = try NWListener(using: .tcp)
            server.service = NWListener.Service(name: Host.current().localizedName, type: PhonePairing.serviceType)
            listener = server
            message = "Starting local sharing…"
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        self.code = code
                        self.message = "On Android, open Sync from Mac and enter this code. Sharing ends after five minutes."
                    case .waiting, .failed:
                        self.stop()
                        self.message = "Local sharing could not start. Check Local Network access in System Settings."
                    default:
                        break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, self.listener === server, self.clients.count < 8 else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection, payload: payload, code: code)
                }
            }
            server.start(queue: .main)
            expiration = Task {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                stop()
                message = "Sharing expired. Start again for a new code."
            }
        } catch {
            message = "Could not start sharing. Check that the camera accounts are available in Keychain."
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        clients.values.forEach { $0.cancel() }
        clients.removeAll()
        expiration?.cancel()
        expiration = nil
        code = nil
        message = ""
    }

    private func accept(_ connection: NWConnection, payload: Data, code: String) {
        let id = ObjectIdentifier(connection)
        clients[id] = connection
        let challenge = PhonePairing.randomBytes(32)
        connection.start(queue: .main)
        connection.send(content: challenge, completion: .contentProcessed { [weak self] error in
            if error != nil { Task { @MainActor in self?.close(id) } }
        })
        connection.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self] proof, _, _, _ in
            Task { @MainActor in
                guard let self, let client = self.clients[id] else { return }
                guard let proof, let frame = try? PhonePairing.frame(for: payload, code: code,
                                                                     challenge: challenge, proof: proof) else {
                    self.close(id)
                    return
                }
                client.send(content: frame, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [weak self] _ in
                    Task { @MainActor in self?.close(id) }
                })
            }
        }
        Task { [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(10))
            if let connection, self?.clients[id] === connection { self?.close(id) }
        }
    }

    private func close(_ id: ObjectIdentifier) {
        clients.removeValue(forKey: id)?.cancel()
    }
}

struct PhoneSharingSheet: View {
    let cameras: [Camera]
    @Environment(\.dismiss) private var dismiss
    @StateObject private var sharing = PhoneSharing()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share Cameras to Android").font(.title2.bold())
            Text("Connect your phone and Mac to the same network. Pairing transfers the saved camera settings and accounts.")
                .foregroundStyle(.secondary)
            if let code = sharing.code {
                let groups = stride(from: 0, to: code.count, by: 5).map { String(code.dropFirst($0).prefix(5)) }
                Text(groups.joined(separator: " "))
                    .font(.title.monospaced().bold())
                    .textSelection(.enabled)
                    .accessibilityLabel(groups.joined(separator: " "))
            }
            if !sharing.message.isEmpty {
                Text(sharing.message).foregroundStyle(.secondary)
            }
            HStack {
                if sharing.code != nil {
                    Button("Stop Sharing", action: sharing.stop)
                } else {
                    Button("Start Sharing") { sharing.start(cameras: cameras) }
                        .disabled(cameras.isEmpty)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onDisappear(perform: sharing.stop)
    }
}
