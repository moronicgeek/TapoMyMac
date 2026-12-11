import SwiftUI

enum PTZDirection: String, CaseIterable, Decodable {
    case left, up, down, right, zoomOut, zoomIn

    var title: String {
        switch self {
        case .left: "Pan Left"
        case .up: "Tilt Up"
        case .down: "Tilt Down"
        case .right: "Pan Right"
        case .zoomOut: "Zoom Out"
        case .zoomIn: "Zoom In"
        }
    }

    var symbol: String {
        switch self {
        case .left: "arrow.left"
        case .up: "arrow.up"
        case .down: "arrow.down"
        case .right: "arrow.right"
        case .zoomOut: "minus.magnifyingglass"
        case .zoomIn: "plus.magnifyingglass"
        }
    }
}

@MainActor
final class CameraPTZ: ObservableObject {
    @Published private(set) var directions: [PTZDirection] = []
    @Published private(set) var moving = false
    @Published private(set) var error: String?
    private var worker: CameraWorker?
    private var session: UUID?

    func start(camera: Camera, credentials: Credentials) {
        let id = UUID()
        session = id
        worker = try? CameraWorker(action: "ptz", camera: camera, credentials: credentials) { [weak self] message in
            guard let self, self.session == id else { return }
            switch message.kind {
            case "ptzCapabilities":
                let supported = message.ptzDirections ?? []
                self.directions = PTZDirection.allCases.filter(supported.contains)
            case "ptzComplete":
                self.moving = false
            case "ptzError", "error":
                self.error = message.message
                self.moving = false
            default:
                break
            }
        } onExit: { [weak self] in
            guard let self, self.session == id else { return }
            self.worker = nil
            if !self.directions.isEmpty {
                self.error = "Camera controls disconnected. Reopen the view to reconnect."
            } else if camera.hasDualLens && self.error == nil {
                self.error = "The camera reported no ONVIF movement controls."
            }
            self.moving = false
        }
    }

    var canMove: Bool { worker != nil && !moving }

    func move(_ direction: PTZDirection) {
        guard let worker, canMove, directions.contains(direction) else { return }
        error = nil
        moving = true
        do {
            try worker.send(["direction": direction.rawValue])
        } catch {
            self.error = "Could not send the PTZ command."
            moving = false
        }
    }

    func stop() {
        session = nil
        worker?.stop()
        worker = nil
        directions = []
        moving = false
        error = nil
    }
}

struct CameraPTZControls: View {
    @ObservedObject var ptz: CameraPTZ
    var showUnavailable = false

    var body: some View {
        if !ptz.directions.isEmpty {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    ForEach(ptz.directions, id: \.self) { direction in
                        Button {
                            ptz.move(direction)
                        } label: {
                            Image(systemName: direction.symbol)
                                .frame(minWidth: 18)
                        }
                        .help(direction.title)
                        .accessibilityLabel(direction.title)
                    }
                }
                .disabled(!ptz.canMove)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Camera movement")
                if let error = ptz.error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        } else if showUnavailable, let error = ptz.error {
            Text(error).font(.caption).foregroundStyle(.secondary)
        }
    }
}
