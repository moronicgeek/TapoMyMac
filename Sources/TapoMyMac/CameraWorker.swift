import Foundation
import Darwin

@MainActor
final class CameraWorker {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var stopping = false
    private let action: String

    init(
        action: String,
        camera: Camera? = nil,
        credentials: Credentials? = nil,
        fields: [String: Any] = [:],
        onMessage: @escaping @MainActor (HelperMessage) -> Void,
        onExit: @escaping @MainActor () -> Void
    ) throws {
        self.action = action
        let bundle = Bundle.main
        let bundledPython = bundle.resourceURL?.appendingPathComponent("CameraRuntime/bin/python3")
        let developmentPython = (bundle.object(forInfoDictionaryKey: "CameraPython") as? String)
            .map { URL(fileURLWithPath: $0) }
        guard let helper = bundle.url(forResource: "camera_bridge", withExtension: "py"),
              let python = [bundledPython, developmentPython].compactMap({ $0 })
                .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) })
        else {
            throw WorkerError.missingRuntime
        }

        var request = fields
        request["action"] = action
        if let camera, let credentials {
            request["host"] = camera.host
            request["port"] = camera.port
            request["cameraKind"] = camera.kind.rawValue
            request["dualLens"] = camera.hasDualLens
            request["username"] = credentials.username
            request["password"] = credentials.password
            if action == "clip" {
                request["playbackPassword"] = credentials.playbackPassword
            }
        }
        let data = try JSONSerialization.data(withJSONObject: request) + Data([10])

        process.executableURL = python
        process.arguments = ["-B", "-u", helper.path]
        var environment = ProcessInfo.processInfo.environment
        let searchPaths: [String?] = [
            bundle.executableURL?.deletingLastPathComponent().path(percentEncoded: false),
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
        ]
        environment["PATH"] = searchPaths.compactMap { $0 }.joined(separator: ":")
        for key in environment.keys {
            if key.lowercased().hasSuffix("_proxy") || key.starts(with: "PYTHON") {
                environment.removeValue(forKey: key)
            }
        }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A camera helper can exit just before the app writes a command.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: data)
        } catch {
            stop()
            throw WorkerError.inputFailed
        }

        let outputHandle = output.fileHandleForReading
        let child = process
        // A detailed 4K frame can exceed 4 MiB after JPEG and base64 encoding.
        let messageLimit = (action == "live" ? 16 : 4) * 1024 * 1024
        DispatchQueue.global(qos: .userInitiated).async {
            var pending = Data()
            let decoder = JSONDecoder()
            // Drain temporary Foundation objects per read, even if the worker runs for hours.
            while autoreleasepool(invoking: {
                let chunk = outputHandle.availableData
                guard !chunk.isEmpty else { return false }
                var start = chunk.startIndex
                while let end = chunk[start...].firstIndex(of: 10) {
                    pending.append(contentsOf: chunk[start..<end])
                    if let message = try? decoder.decode(HelperMessage.self, from: pending) {
                        DispatchQueue.main.async { onMessage(message) }
                    }
                    pending.removeAll(keepingCapacity: true)
                    start = chunk.index(after: end)
                }
                pending.append(contentsOf: chunk[start...])
                if pending.count > messageLimit {
                    child.terminate()
                    return false
                }
                return true
            }) {}
            child.waitUntilExit()
            DispatchQueue.main.async { onExit() }
        }
        let limits = ["test": 30.0, "clip": 240.0, "discover": 12.0]
        if let limit = limits[action] {
            DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
                guard let self, self.process.isRunning, !self.stopping else { return }
                self.stop()
            }
        }
    }

    func send(_ fields: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: fields) + Data([10])
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        try? input.fileHandleForWriting.close()
        let child = process
        // Give PTZ time to finish a bounded movement and send Stop.
        let grace = ["watch": 15.0, "ptz": 10.0][action] ?? 1.0
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            guard child.isRunning else { return }
            child.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
    }

    private enum WorkerError: LocalizedError {
        case missingRuntime, inputFailed

        var errorDescription: String? {
            switch self {
            case .missingRuntime: return "Camera helper unavailable. Build the app using the setup script."
            case .inputFailed: return "Could not start the camera helper."
            }
        }
    }
}
