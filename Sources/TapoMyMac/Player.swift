import AppKit
import AVKit
import SwiftUI

enum LiveQuality: String, CaseIterable, Identifiable {
    case standard, high

    var id: Self { self }
    var title: String { self == .high ? "High Quality" : "Standard" }
}

enum LiveLens: String {
    case wide, telephoto
}

@MainActor
final class Playback: ObservableObject {
    @Published private(set) var status = ""
    @Published private(set) var frame: NSImage?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var liveCamera: Camera?
    @Published private(set) var liveQuality = LiveQuality.high
    @Published private(set) var liveLens = LiveLens.wide
    @Published private(set) var liveResolution = ""
    let ptz = CameraPTZ()
    private var worker: CameraWorker?
    private var token: UUID?
    private var folder: URL?
    private var switchingStream = false
    private var openingRecording = false

    func open(camera: Camera, alert: CameraAlert?, quality: LiveQuality = .high, lens: LiveLens = .wide) {
        stop()
        liveCamera = alert == nil ? camera : nil
        liveQuality = quality
        liveLens = camera.hasDualLens ? lens : .wide
        let id = UUID()
        token = id
        status = alert == nil ? "Connecting to live stream…" : "Looking for recording…"
        do {
            let credentials = try Keychain.read(camera.id)
            var fields: [String: Any] = [:]
            if let alert {
                let directory = try Self.makeStagingFolder(id)
                folder = directory
                fields["output"] = directory.path
                fields["eventTime"] = alert.time.timeIntervalSince1970
            } else {
                fields["quality"] = quality.rawValue
                fields["lens"] = liveLens.rawValue
                if !camera.hasDualLens || liveLens == .telephoto {
                    ptz.start(camera: camera, credentials: credentials)
                }
            }
            let directory = folder
            worker = try CameraWorker(
                action: alert == nil ? "live" : "clip", camera: camera, credentials: credentials, fields: fields
            ) { [weak self] message in
                guard let self, self.token == id, !self.switchingStream else { return }
                self.receive(message, directory: directory)
            } onExit: { [weak self] in
                guard let self, self.token == id else {
                    if let directory { try? FileManager.default.removeItem(at: directory) }
                    return
                }
                self.worker = nil
                if self.switchingStream, let camera = self.liveCamera {
                    self.open(camera: camera, alert: nil, quality: self.liveQuality, lens: self.liveLens)
                    return
                }
                if self.player == nil, !self.openingRecording, !self.status.hasSuffix(".") {
                    self.status = alert == nil ? "The live stream ended." : "Could not open the recording."
                }
            }
        } catch {
            if let folder { try? FileManager.default.removeItem(at: folder) }
            folder = nil
            status = error.localizedDescription
        }
    }

    func selectQuality(_ quality: LiveQuality) {
        guard liveQuality != quality else { return }
        liveQuality = quality
        switchStream()
    }

    func selectLens(_ lens: LiveLens) {
        guard liveCamera?.hasDualLens == true, liveLens != lens else { return }
        liveLens = lens
        switchStream()
    }

    private func switchStream() {
        guard let camera = liveCamera, !switchingStream else { return }
        if let worker {
            switchingStream = true
            ptz.stop()
            frame = nil
            liveResolution = ""
            status = "Switching live stream…"
            worker.stop()
        } else {
            open(camera: camera, alert: nil, quality: liveQuality, lens: liveLens)
        }
    }

    func stop() {
        token = nil
        ptz.stop()
        switchingStream = false
        openingRecording = false
        worker?.stop()
        if worker == nil, let folder { try? FileManager.default.removeItem(at: folder) }
        worker = nil
        folder = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        frame = nil
        liveCamera = nil
        liveResolution = ""
    }

    private func receive(_ message: HelperMessage, directory: URL?) {
        switch message.kind {
        case "status", "error":
            status = message.message ?? "Video is unavailable."
        case "format":
            liveResolution = message.message ?? ""
        case "frame":
            if let encoded = message.frame, let data = Data(base64Encoded: encoded),
               let image = NSImage(data: data) {
                frame = image
                status = ""
            }
        case "clip":
            guard let directory, let name = message.message,
                  name == (name as NSString).lastPathComponent,
                  name.hasSuffix(".mp4") else { return }
            let url = directory.appendingPathComponent(name)
            let asset = AVURLAsset(url: url)
            let videoID = token
            openingRecording = true
            status = "Opening recording…"
            Task { @MainActor [weak self] in
                guard let self, self.token == videoID else { return }
                defer {
                    if self.token == videoID { self.openingRecording = false }
                }
                do {
                    let playable = try await asset.load(.isPlayable)
                    guard self.token == videoID else { return }
                    guard playable else {
                        self.status = "The downloaded recording could not be played."
                        return
                    }
                    let video = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                    self.player = video
                    self.status = ""
                    video.play()
                } catch {
                    if self.token == videoID { self.status = "The downloaded recording could not be played." }
                }
            }
        default:
            break
        }
    }

    static func cleanStaleClips() {
        guard let root = try? cacheRoot(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.contentModificationDateKey]
              ) else { return }
        let yesterday = Date().addingTimeInterval(-86_400)
        for file in files {
            guard UUID(uuidString: file.lastPathComponent) != nil,
                  let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified < yesterday else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func makeStagingFolder(_ id: UUID) throws -> URL {
        let directory = try cacheRoot().appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    private static func cacheRoot() throws -> URL {
        let caches = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let root = caches.appendingPathComponent("com.tapomymac.app/Clips", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        return root
    }
}

struct PlaybackWindow: View {
    @ObservedObject var playback: Playback

    var body: some View {
        VStack(spacing: 0) {
            if playback.liveCamera != nil {
                HStack {
                    LiveLensPicker(playback: playback)
                    Text(playback.liveResolution).foregroundStyle(.secondary)
                    Spacer()
                    Picker("Quality", selection: Binding(
                        get: { playback.liveQuality }, set: { playback.selectQuality($0) }
                    )) {
                        ForEach(LiveQuality.allCases) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            PlaybackSurface(playback: playback)
            if playback.liveCamera != nil {
                CameraPTZControls(ptz: playback.ptz, showUnavailable: playback.liveLens == .telephoto)
            }
        }
        .frame(minWidth: 560, minHeight: 340)
        .onDisappear { playback.stop() }
    }
}

struct LiveLensPicker: View {
    @ObservedObject var playback: Playback

    var body: some View {
        if playback.liveCamera?.hasDualLens == true {
            Picker("Lens", selection: Binding(get: { playback.liveLens }, set: playback.selectLens)) {
                Text("Wide-angle").tag(LiveLens.wide)
                Text("Telephoto").tag(LiveLens.telephoto)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }
    }
}

struct PlaybackSurface: View {
    @ObservedObject var playback: Playback

    var body: some View {
        ZStack {
            Color.black
            if let player = playback.player {
                RecordedVideoView(player: player)
            } else if let frame = playback.frame {
                Image(nsImage: frame).resizable().scaledToFit()
            }
            if !playback.status.isEmpty {
                Text(playback.status)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(10)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 7))
            }
        }
    }
}
