import Foundation
import OSLog

final class MotionLights {
    private struct Alert {
        let rule: LightRule
        let original: StripState
        var timer: DispatchWorkItem
    }

    // One queue owns the status reply port and the original state of each strip.
    private let queue = DispatchQueue(label: "com.tapomymac.motion-lights", qos: .utility)
    private let control: StripControl
    private let log = Logger(subsystem: "com.tapomymac.menubar", category: "MotionLights")
    private var alerts: [String: Alert] = [:]
    private var addresses: [String: String] = [:]
    var onConnection: ((LightRule, LightRule, Bool) -> Void)?

    init(control: StripControl = GoveeLAN()) {
        self.control = control
    }

    func discover(completion: @escaping (Result<[DiscoveredStrip], Error>) -> Void) {
        queue.async {
            let result = Result { try self.control.discover() }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func check(_ rule: LightRule, completion: @escaping (Result<(LightRule, StripState), Error>) -> Void) {
        queue.async {
            let result = Result { try self.resolve(rule) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func refresh(_ rules: [LightRule], scan: Bool, completion: @escaping () -> Void) {
        queue.async {
            var found = scan ? try? self.control.discover() : nil
            var checked = Set<String>()
            for rule in rules where rule.valid && checked.insert(rule.key).inserted {
                _ = try? self.resolve(rule, discovery: &found)
            }
            DispatchQueue.main.async { completion() }
        }
    }

    private func resolve(_ rule: LightRule) throws -> (LightRule, StripState) {
        var discovery: [DiscoveredStrip]?
        return try resolve(rule, discovery: &discovery)
    }

    private func resolve(_ rule: LightRule, discovery: inout [DiscoveredStrip]?) throws -> (LightRule, StripState) {
        var target = rule
        if let id = rule.deviceID, let host = addresses[id] { target.host = host }
        var connected = false
        defer {
            let resolved = target
            let online = connected
            DispatchQueue.main.async { self.onConnection?(rule, resolved, online) }
        }

        // Older profiles have only an address. Link them solely to a reply from that address.
        let match = discovery?.first(where: rule.matches)
        let direct = match ?? (try? control.identify(target.host))
        if let direct, rule.deviceID == nil || direct.id == rule.deviceID {
            target.select(direct)
        }

        let state: StripState
        do {
            if let id = target.deviceID, direct?.id != id {
                throw direct == nil ? StripError.noReply : StripError.wrongDevice
            }
            state = try control.status(target.host)
        } catch {
            if discovery == nil { discovery = try control.discover() }
            guard let strip = discovery?.first(where: target.matches) else { throw error }
            target.select(strip)
            state = try control.status(target.host)
        }
        connected = true
        if let id = target.deviceID { addresses[id] = target.host }
        return (target, state)
    }

    func trigger(_ rule: LightRule) {
        guard rule.valid else { return }
        queue.async { self.start(rule) }
    }

    private func scheduleRestore(for key: String, after seconds: Int) -> DispatchWorkItem {
        let timer = DispatchWorkItem { [weak self] in self?.restore(key) }
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: timer)
        return timer
    }

    private func extend(_ key: String, seconds: Int) -> Bool {
        guard var existing = alerts[key] else { return false }
        existing.timer.cancel()
        existing.timer = scheduleRestore(for: key, after: seconds)
        alerts[key] = existing
        return true
    }

    private func start(_ rule: LightRule) {
        guard !extend(rule.key, seconds: rule.seconds) else { return }
        do {
            let (target, state) = try resolve(rule)
            // A second camera can still have the original IP-only rule while the ID is being saved.
            guard !extend(target.key, seconds: rule.seconds) else { return }
            guard !rule.onlyWhenOff || state.onOff == 0 else { return }
            if state.onOff == 0 { try control.setPower(true, host: target.host) }
            do {
                try control.setColor(rule.color, kelvin: 0, host: target.host)
            } catch {
                if state.onOff == 0 { try? control.setPower(false, host: target.host) }
                throw error
            }
            let timer = scheduleRestore(for: target.key, after: rule.seconds)
            alerts[target.key] = Alert(rule: target, original: state, timer: timer)
        } catch {
            log.error("Could not start strip alert: \(error.localizedDescription)")
        }
    }

    private func restore(_ key: String) {
        guard let alert = alerts.removeValue(forKey: key) else { return }
        alert.timer.cancel()
        do {
            let (target, now) = try resolve(alert.rule)
            let old = alert.original
            guard now.matchesAlert(alert.rule.color, brightness: old.brightness) else { return }
            try control.setColor(old.color, kelvin: old.colorTemInKelvin, host: target.host)
            if old.onOff == 0 { try control.setPower(false, host: target.host) }
        } catch {
            log.error("Could not restore strip: \(error.localizedDescription)")
        }
    }

    func finish(completion: @escaping () -> Void = {}) {
        queue.async {
            for key in Array(self.alerts.keys) { self.restore(key) }
            DispatchQueue.main.async { completion() }
        }
    }
}
