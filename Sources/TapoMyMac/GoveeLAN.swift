import Darwin
import Foundation

struct StripColor: Codable, Equatable {
    var r: UInt8
    var g: UInt8
    var b: UInt8

    static let amber = StripColor(r: 255, g: 128, b: 0)
}

private func validStripHost(_ host: String) -> Bool {
    var ip = in_addr()
    guard inet_pton(AF_INET, host, &ip) == 1 else { return false }
    let first = UInt32(bigEndian: ip.s_addr) >> 24
    return first > 0 && first < 224
}

struct LightRule: Codable, Equatable {
    var host = ""
    var deviceID: String?
    var trigger = Detection.person
    var color = StripColor.amber
    var seconds = 10
    var onlyWhenOff = false

    var key: String { deviceID ?? host }

    func matches(_ strip: DiscoveredStrip) -> Bool {
        if let deviceID { return deviceID == strip.id }
        return host == strip.host
    }

    mutating func select(_ strip: DiscoveredStrip) {
        host = strip.host
        deviceID = strip.id
    }

    var valid: Bool {
        validStripHost(host) && (1...120).contains(seconds)
    }
}

struct StripState: Decodable {
    let onOff: Int
    let brightness: Int
    let color: StripColor
    let colorTemInKelvin: Int

    func matchesAlert(_ color: StripColor, brightness: Int) -> Bool {
        onOff == 1 && self.brightness == brightness && self.color == color && colorTemInKelvin == 0
    }
}

private struct GoveeReply<Payload: Decodable>: Decodable {
    struct Message: Decodable {
        let cmd: String
        let data: Payload
    }
    let msg: Message
}

struct DiscoveredStrip: Identifiable, Equatable {
    let id: String
    let model: String
    let host: String

    init?(packet: Data, sender: String) {
        struct Device: Decodable { let device: String; let sku: String }
        guard let reply = try? JSONDecoder().decode(GoveeReply<Device>.self, from: packet),
              reply.msg.cmd == "scan", !reply.msg.data.device.isEmpty, !reply.msg.data.sku.isEmpty,
              validStripHost(sender) else { return nil }
        id = reply.msg.data.device.uppercased()
        model = reply.msg.data.sku
        host = sender
    }
}

protocol StripControl {
    func discover() throws -> [DiscoveredStrip]
    func identify(_ host: String) throws -> DiscoveredStrip?
    func status(_ host: String) throws -> StripState
    func setPower(_ on: Bool, host: String) throws
    func setColor(_ color: StripColor, kelvin: Int, host: String) throws
}

enum StripError: LocalizedError {
    case noReply, wrongDevice, invalidResponse, socket(Int32)

    var errorDescription: String? {
        switch self {
        case .noReply: return "No reply from the strip. Check its IP address and LAN Control in Govee Home."
        case .wrongDevice: return "Another device is using this address. Scan for the linked strip."
        case .invalidResponse: return "The strip returned an unsupported status."
        case .socket(let code): return "Govee LAN: " + String(cString: strerror(code))
        }
    }
}

// Govee sends status replies to UDP 4002, even when the request came from another port.
struct GoveeLAN: StripControl {
    var replyPort: UInt16 = 4002
    var controlPort: UInt16 = 4003

    private func address(_ host: String, port: UInt16) throws -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { throw StripError.socket(EINVAL) }
        return addr
    }

    private func withAddress<T>(_ addr: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func withSocket<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw StripError.socket(errno) }
        defer { close(fd) }
        return try body(fd)
    }

    private func send(_ command: String, data: [String: Any], host: String, port: UInt16? = nil, fd: Int32) throws {
        let packet = try JSONSerialization.data(withJSONObject: ["msg": ["cmd": command, "data": data]])
        var target = try address(host, port: port ?? controlPort)
        let sent = withAddress(&target) { addr, length in
            packet.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, addr, length) }
        }
        guard sent == packet.count else { throw StripError.socket(errno) }
    }

    private func withReplySocket<T>(_ body: (Int32) throws -> T) throws -> T {
        try withSocket { fd in
            var local = try address("0.0.0.0", port: replyPort)
            guard withAddress(&local, { bind(fd, $0, $1) }) == 0 else { throw StripError.socket(errno) }
            return try body(fd)
        }
    }

    private func receive(_ fd: Int32, until deadline: TimeInterval) throws -> (Data, in_addr)? {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
            if ready == 0 { return nil }
            if ready < 0 {
                if errno == EINTR { continue }
                throw StripError.socket(errno)
            }
            var bytes = [UInt8](repeating: 0, count: 4096)
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &bytes, bytes.count, 0, $0, &length)
                }
            }
            guard count >= 0 else { throw StripError.socket(errno) }
            return (Data(bytes.prefix(count)), peer.sin_addr)
        }
    }

    // The strip can answer a directed discovery request even when the router filters multicast.
    func identify(_ host: String) throws -> DiscoveredStrip? {
        let target = try address(host, port: 4001)
        return try withReplySocket { fd in
            try send("scan", data: ["account_topic": "reserve"], host: host, port: 4001, fd: fd)
            let deadline = ProcessInfo.processInfo.systemUptime + 0.6
            while let (packet, sender) = try receive(fd, until: deadline) {
                guard sender.s_addr == target.sin_addr.s_addr else { continue }
                if let strip = DiscoveredStrip(packet: packet, sender: host) { return strip }
            }
            return nil
        }
    }

    func discover() throws -> [DiscoveredStrip] {
        let group = "239.255.255.250"
        let multicast = try address(group, port: 4001).sin_addr
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { throw StripError.socket(errno) }
        defer { freeifaddrs(list) }

        return try withReplySocket { fd in
            var interfaces: [in_addr] = []
            var joinError = ENETDOWN
            var current = list
            while let entry = current?.pointee {
                current = entry.ifa_next
                let flags = Int32(bitPattern: entry.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_MULTICAST != 0,
                      flags & IFF_LOOPBACK == 0, let addr = entry.ifa_addr,
                      addr.pointee.sa_family == AF_INET else { continue }
                let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var membership = ip_mreq(imr_multiaddr: multicast, imr_interface: ip)
                if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership,
                              socklen_t(MemoryLayout<ip_mreq>.size)) == 0 {
                    interfaces.append(ip)
                } else {
                    joinError = errno
                }
            }
            guard !interfaces.isEmpty else { throw StripError.socket(joinError) }
            var devices: [String: DiscoveredStrip] = [:]
            for _ in 0..<2 {
                var sent = false
                var lastError: Error = StripError.socket(ENETUNREACH)
                for var ip in interfaces {
                    guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ip,
                                     socklen_t(MemoryLayout<in_addr>.size)) == 0 else {
                        lastError = StripError.socket(errno)
                        continue
                    }
                    do {
                        try send("scan", data: ["account_topic": "reserve"], host: group, port: 4001, fd: fd)
                        sent = true
                    } catch { lastError = error }
                }
                guard sent else { throw lastError }
                let deadline = ProcessInfo.processInfo.systemUptime + 1.25
                while let (packet, sender) = try receive(fd, until: deadline) {
                    var peer = sender
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    guard inet_ntop(AF_INET, &peer, &buffer, socklen_t(buffer.count)) != nil,
                          let strip = DiscoveredStrip(packet: packet, sender: String(cString: buffer)) else { continue }
                    devices[strip.id] = strip
                }
            }
            return devices.values.sorted { ($0.model, $0.id) < ($1.model, $1.id) }
        }
    }

    func status(_ host: String) throws -> StripState {
        let target = try address(host, port: controlPort)
        return try withReplySocket { fd in
            for _ in 0..<2 {
                try send("devStatus", data: [:], host: host, fd: fd)
                let deadline = ProcessInfo.processInfo.systemUptime + 0.75
                while let (packet, sender) = try receive(fd, until: deadline) {
                    guard sender.s_addr == target.sin_addr.s_addr,
                          let reply = try? JSONDecoder().decode(GoveeReply<StripState>.self, from: packet),
                          reply.msg.cmd == "devStatus" else { continue }
                    let state = reply.msg.data
                    guard (0...1).contains(state.onOff), (0...100).contains(state.brightness),
                          state.colorTemInKelvin == 0 || (2000...9000).contains(state.colorTemInKelvin)
                    else { throw StripError.invalidResponse }
                    return state
                }
            }
            throw StripError.noReply
        }
    }

    func setPower(_ on: Bool, host: String) throws {
        try withSocket { try send("turn", data: ["value": on ? 1 : 0], host: host, fd: $0) }
    }

    func setColor(_ color: StripColor, kelvin: Int, host: String) throws {
        try withSocket {
            try send("colorwc", data: ["color": ["r": color.r, "g": color.g, "b": color.b],
                                       "colorTemInKelvin": kelvin], host: host, fd: $0)
        }
    }
}
