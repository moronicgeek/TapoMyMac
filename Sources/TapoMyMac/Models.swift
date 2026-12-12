import Foundation
import Security

enum Detection: String, Codable, CaseIterable {
    case motion, person

    var title: String {
        self == .person ? "Person detected" : "Motion detected"
    }

    var symbol: String {
        self == .person ? "person.fill" : "circle.fill"
    }
}

struct Camera: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case tapo, onvif, ezviz

        var id: Self { self }
        var title: String {
            switch self {
            case .tapo: "TP-Link Tapo"
            case .onvif: "Other ONVIF camera"
            case .ezviz: "EZVIZ"
            }
        }

        var defaultPort: Int {
            switch self {
            case .tapo: 2020
            case .onvif: 80
            case .ezviz: 554
            }
        }
    }

    var id = UUID()
    var name = ""
    var host = ""
    var port = 2020
    var muted = false
    var dualLens: Bool?
    var lightRule: LightRule?
    private var cameraKind: Kind?

    var hasDualLens: Bool { kind == .tapo && dualLens == true }

    var kind: Kind {
        get { cameraKind ?? .tapo }
        set { cameraKind = newValue }
    }
}

struct Credentials: Codable {
    var username = ""
    var password = ""
    var playbackPassword = ""
}

struct CameraAlert: Codable, Identifiable {
    var id = UUID()
    let cameraID: UUID
    let cameraName: String
    let detection: Detection
    let time: Date
    let cameraTime: Date
    var source: String?

    var detectionTitle: String {
        guard let source else { return detection.title }
        return "\(detection.title) · Source \(source)"
    }
}

struct CameraState {
    static let minimumHighlight: TimeInterval = 8

    var status = "Connecting…"
    var active = Set<Detection>()
    var alerts: [Detection: CameraAlert] = [:]
    private var lastActive = Set<Detection>()
    private var activePersonSources = Set<String>()
    private var highlightUntil: [Detection: Date] = [:]

    init(status: String = "Connecting…") {
        self.status = status
    }

    var latest: CameraAlert? {
        active.compactMap { alerts[$0] }.max { $0.time < $1.time }
    }

    mutating func record(_ detection: Detection, active isActive: Bool, source: String? = nil,
                         personSources: [String]? = nil, receivedAt: Date = .now) -> Bool {
        var sourceStarted = false
        if detection == .person {
            let current = Set(personSources ?? [])
            if let source { sourceStarted = current.contains(source) && !activePersonSources.contains(source) }
            activePersonSources = current
        }
        if isActive {
            active.insert(detection)
            let started = lastActive.insert(detection).inserted || sourceStarted
            if started {
                highlightUntil[detection] = receivedAt.addingTimeInterval(Self.minimumHighlight)
            }
            return started
        }
        active.remove(detection)
        lastActive.remove(detection)
        alerts[detection] = nil
        return false
    }

    func iconActivity(at time: Date) -> (detections: Set<Detection>, expiresAt: Date?) {
        let recent = highlightUntil.filter { !active.contains($0.key) && $0.value > time }
        return (active.union(recent.keys), recent.values.min())
    }
}

struct HelperMessage: Decodable {
    let kind: String
    let detection: Detection?
    let active: Bool?
    let source: String?
    let personSources: [String]?
    let timestamp: Double?
    let clockOffset: Double?
    let message: String?
    let frame: String?
    let host: String?
    let port: Int?
    let name: String?
    let cameraKind: Camera.Kind?
    let dualLens: Bool?
    let ptzDirections: [PTZDirection]?
}

enum Keychain {
    private static func query(_ camera: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.tapomymac.camera",
            kSecAttrAccount as String: camera.uuidString,
        ]
    }

    static func read(_ camera: UUID) throws -> Credentials {
        var request = query(camera)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainError(status: status)
        }
        return try JSONDecoder().decode(Credentials.self, from: data)
    }

    static func save(_ credentials: Credentials, for camera: UUID) throws {
        let request = query(camera)
        let data = try JSONEncoder().encode(credentials)
        let changes = [kSecValueData as String: data]
        var status = SecItemUpdate(request as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(request.merging(changes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func remove(_ camera: UUID) throws {
        let status = SecItemDelete(query(camera) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    private struct KeychainError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain is unavailable."
        }
    }
}
