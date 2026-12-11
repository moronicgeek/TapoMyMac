import SwiftUI

@MainActor
final class CameraDashboard: ObservableObject {
    @Published private(set) var previews: [UUID: Playback] = [:]

    func update(_ cameras: [Camera]) {
        let ids = Set(cameras.map(\.id))
        for id in previews.keys.filter({ !ids.contains($0) }) {
            previews.removeValue(forKey: id)?.stop()
        }
        for camera in cameras {
            if let preview = previews[camera.id] {
                if preview.liveCamera?.host != camera.host || preview.liveCamera?.port != camera.port
                    || preview.liveCamera?.kind != camera.kind || preview.liveCamera?.hasDualLens != camera.hasDualLens {
                    preview.open(camera: camera, alert: nil, quality: .high)
                }
            } else {
                let preview = Playback()
                previews[camera.id] = preview
                preview.open(camera: camera, alert: nil, quality: .high)
            }
        }
    }

    func stop() {
        previews.values.forEach { $0.stop() }
        previews.removeAll()
    }
}

struct CameraDashboardWindow: View {
    @ObservedObject var watcher: Watcher
    @ObservedObject var dashboard: CameraDashboard
    let showCameras: () -> Void
    let showLive: (Camera, LiveLens) -> Void

    var body: some View {
        Group {
            if watcher.cameras.isEmpty {
                ContentUnavailableView {
                    Label("No Cameras", systemImage: "video")
                } description: {
                    Text("Add a camera to see its live feed here.")
                } actions: {
                    Button("Manage Cameras…", action: showCameras)
                }
            } else {
                GeometryReader { layout in
                    let count = min(watcher.cameras.count, max(1, Int((layout.size.width - 20) / 270)))
                    let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: count)
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(watcher.cameras) { camera in
                                if let preview = dashboard.previews[camera.id] {
                                    CameraPreviewTile(camera: camera, playback: preview) { showLive(camera, preview.liveLens) }
                                }
                            }
                        }
                        .padding(16)
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 380)
        .onChange(of: watcher.cameras) { _, cameras in dashboard.update(cameras) }
    }
}

private struct CameraPreviewTile: View {
    let camera: Camera
    @ObservedObject var playback: Playback
    let showLive: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(camera.name).font(.headline).lineLimit(1)
                Spacer()
                if !playback.liveResolution.isEmpty {
                    Text(playback.liveResolution).font(.caption).foregroundStyle(.secondary)
                }
                Button(action: showLive) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .help("Open High Quality Live View")
                .accessibilityLabel("Open \(camera.name) in High Quality")
            }
            PlaybackSurface(playback: playback)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            LiveLensPicker(playback: playback)
            CameraPTZControls(ptz: playback.ptz, showUnavailable: playback.liveLens == .telephoto)
        }
    }
}
