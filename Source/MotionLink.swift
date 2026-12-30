import CoreMedia
import Foundation
import Network
import os
import simd

/// Receives the motion stream over the glasses' USB network link. Read-only: it never sends anything.
final class MotionLink: @unchecked Sendable {
    struct Snapshot {
        var live = false, connected = false, steady = false,  // steady: the sensor's own error has been measured
            blocked = false,  // blocked: macOS is waiting for Local Network permission
            detour = false  // detour: a VPN has taken over the way to the glasses
        var hz = 0, yaw = 0.0, pitch = 0.0, roll = 0.0
    }

    /// Where the sensor was pointing at one moment, on the Mac's clock.
    struct Pose {
        let time: Double, q: simd_quatd, travel: SIMD3<Double>, restarts: Int, rate: SIMD3<Double>, pull: SIMD3<Double>, mount: simd_quatd,
            yawZero: Double
    }

    private let poses = OSAllocatedUnfairLock(initialState: [Pose]())
    private var clockOffset: Double?  // Mac clock minus glasses clock
    private var restartBase = 0
    private static let mountKey = "sensorMount", biasKey = "gyroError"
    private var biasSaved = 0.0

    static func now() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    /// The room as it will be seen at `time`, which is when the frame being drawn will be on the display.
    /// Turns room axes (x right, y up, z ahead of where Recenter was pressed) into view axes.
    func view(at time: Double) -> simd_double3x3? {
        guard let p = poses.withLock({ $0.last }), Self.now() - p.time < 0.4 else { return nil }
        let ahead = max(0, min(0.09, time - p.time))
        return HeadView.matrix(q: p.q, rate: p.rate + p.pull * ahead * 0.5, mount: p.mount, yawZero: p.yawZero, ahead: ahead)
    }

    /// The newest reading, or nil when the stream is quiet.
    var latest: Pose? { poses.withLock { $0.last }.flatMap { Self.now() - $0.time < 0.4 ? $0 : nil } }

    /// How fast the head is turning, in radians a second.
    var turning: Double { poses.withLock { $0.last.map { simd_length($0.rate) } ?? 0 } }

    /// About the last 30 seconds.
    func recentPoses() -> [Pose] { poses.withLock { $0 } }

    func pose(at time: Double) -> Pose? {
        poses.withLock { all in
            guard let first = all.first, let last = all.last, time >= first.time, time < last.time + 0.1 else { return nil }
            var lo = 0, hi = all.count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if all[mid].time < time { lo = mid + 1 } else { hi = mid }
            }
            return all[lo]  // samples are 1 ms apart, so the nearest one is close enough
        }
    }

    var mount: simd_quatd { queue.sync { tracker.mount } }

    private let addresses: [String]
    private let queue = DispatchQueue(label: "eye.motion")
    private let shared = OSAllocatedUnfairLock(initialState: Snapshot())
    // Everything below is only touched on `queue`.
    private var connection: NWConnection?
    private var parser = MotionParser(), tracker = HeadTracker()
    private var attempt = 0, count = 0, connected = false, refused = false
    private var lastData = Date(), wasUp = false, wasLive = false, retryAfter = 4.0
    private var timer: DispatchSourceTimer?

    var snapshot: Snapshot { shared.withLock { $0 } }

    init(addresses: [String] = ["169.254.2.1", "169.254.1.1"]) {
        self.addresses = addresses
        queue.async { self.connect() }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.everySecond() }
        t.resume()
        timer = t
    }

    func recenter() {
        queue.async {
            self.tracker.recenter()
            UserDefaults.standard.set(
                [self.tracker.mount.imag.x, self.tracker.mount.imag.y, self.tracker.mount.imag.z, self.tracker.mount.real],
                forKey: Self.mountKey)
            self.publish()
        }
    }

    /// Only ever over the glasses' own USB link. Left to itself, the system sometimes looks for them over Wi-Fi just after they are
    /// plugged in, is refused, and head tracking stays off for minutes while the windows hang in front like a screen.
    static func overUSB(to address: String) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 4
        let p = NWParameters(tls: nil, tcp: tcp)
        p.prohibitedInterfaceTypes = [.wifi, .cellular]
        if let name = usbLink(to: address), let i = links.currentPath.availableInterfaces.first(where: { $0.name == name }) {
            p.requiredInterface = i
        }
        return p
    }
    private static let links: NWPathMonitor = {
        let m = NWPathMonitor()
        m.start(queue: DispatchQueue(label: "links"))
        return m
    }()
    /// The name of the network link that shares an address range with the glasses, such as "en10".
    static func usbLink(to address: String) -> String? {
        let want = address.split(separator: ".").prefix(3).joined(separator: ".") + "."
        guard want.hasPrefix("169.254.") else { return nil }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let a = next?.pointee {
            next = a.ifa_next
            guard let s = a.ifa_addr, s.pointee.sa_family == UInt8(AF_INET) else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(s, socklen_t(s.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST)
            if String(cString: text).hasPrefix(want) { return String(cString: a.ifa_name) }
        }
        return nil
    }

    private func connect() {
        connection?.cancel()
        connected = false
        restartBase += tracker.restarts
        let facing = tracker.restarts > 0 ? tracker.angles.yaw * .pi / 180 : tracker.resumeYaw
        let known = tracker.restarts > 0 && tracker.doubt < 0.001 ? (tracker.bias, tracker.doubt) : nil
        parser = MotionParser()
        tracker = HeadTracker()
        tracker.resumeYaw = facing
        clockOffset = nil
        // The gyro's resting error hardly changes, so start from the last one that was measured properly.
        if let k = known {
            tracker.trust(k.0, doubt: max(0.0002, k.1))
        } else if let b = UserDefaults.standard.array(forKey: Self.biasKey) as? [Double], b.count == 3 {
            tracker.trust(SIMD3(b[0], b[1], b[2]), doubt: 0.0004)
        }
        poses.withLock { $0.removeAll() }
        if let m = UserDefaults.standard.array(forKey: Self.mountKey) as? [Double], m.count == 4 {
            tracker.mount = simd_quatd(ix: m[0], iy: m[1], iz: m[2], r: m[3])
        }
        lastData = Date()
        refused = false
        // While a VPN is on, macOS doesn't list the glasses' link among those an app may insist on, and sends everything into the VPN.
        // A plain socket can be tied to the link by its name, so that is used then. Still only listening.
        turn += 1
        let host = addresses[attempt % addresses.count], way = Self.overUSB(to: host)
        attempt += 1
        connection = nil
        if way.requiredInterface == nil, Self.usbLink(to: host) != nil {
            let mine = turn
            Task { [weak self] in
                var wire: Wire?
                do {
                    let w = try await Wire(host, 52998, .socket)
                    wire = w
                    while let self {
                        let d = try await w.read(within: 3)
                        guard
                            self.queue.sync(execute: {
                                guard mine == self.turn else { return false }
                                self.connected = true
                                self.refused = false
                                self.lastData = Date()
                                self.take(self.parser.add(d))
                                self.publish()
                                return true
                            })
                        else { break }
                    }
                } catch {
                    self?.queue.async { [weak self] in
                        guard let self, mine == self.turn else { return }
                        self.connected = false
                        self.refused = true
                    }
                }
                wire?.close()
            }
        } else {
            let c = NWConnection(host: NWEndpoint.Host(host), port: 52998, using: way)
            connection = c
            c.stateUpdateHandler = { [weak self, weak c] state in
                guard let self, let c, c === self.connection else { return }
                let blocked = c.currentPath?.unsatisfiedReason == .localNetworkDenied
                self.shared.withLock { $0.blocked = blocked }
                switch state {
                case .ready:
                    self.connected = true
                    self.refused = false
                    self.receive(c)
                case .waiting(let e), .failed(let e):
                    self.connected = false
                    self.refused = true
                    log.debug("motion link: \(String(describing: e), privacy: .public)")
                default: break
                }
            }
            c.start(queue: queue)
        }
    }
    private var turn = 0
    /// Is the Mac sending what is meant for the glasses somewhere else, like into a VPN? Asks which way it would go, and sends nothing.
    static func detoured(_ address: String) -> Bool {
        guard usbLink(to: address) != nil else { return false }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(fd) }
        var to = sockaddr_in(), me = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        to.sin_len = UInt8(n)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = UInt16(9).bigEndian
        inet_pton(AF_INET, address, &to.sin_addr)
        let ok = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, n) } } == 0
        guard ok else { return false }
        _ = withUnsafeMutablePointer(to: &me) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
        return !String(cString: inet_ntoa(me.sin_addr)).hasPrefix("169.254.")
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, ended, error in
            guard let self, c === self.connection else { return }
            if let data, !data.isEmpty {
                self.lastData = Date()
                self.take(self.parser.add(data))
                self.publish()
            }
            if !ended, error == nil { self.receive(c) } else { self.connected = false }
        }
    }

    private func take(_ samples: [MotionSample]) {
        guard let newest = samples.last else { return }
        // The least-delayed packets show the true offset between the clocks. The small
        // upward creep lets it follow the two clocks drifting apart.
        let offset = Self.now() - newest.time
        clockOffset = min(offset, (clockOffset ?? offset) + 5e-5 * Double(samples.count) / 1000)
        var new: [Pose] = []
        for s in samples {
            tracker.resumeYaw = tracker.restarts > 0 ? tracker.angles.yaw * .pi / 180 : tracker.resumeYaw
            tracker.add(s)
            new.append(
                Pose(
                    time: s.time + clockOffset!, q: tracker.q, travel: tracker.travel, restarts: restartBase + tracker.restarts,
                    rate: tracker.rate, pull: tracker.pull, mount: tracker.mount, yawZero: tracker.yawZero))
        }
        count += samples.count
        let batch = new
        poses.withLock {
            $0 += batch
            if $0.count > 36000 { $0.removeFirst($0.count - 30000) }
        }
    }

    private func publish() {
        let a = tracker.angles
        shared.withLock {
            $0.yaw = a.yaw
            $0.pitch = a.pitch
            $0.roll = a.roll
        }
    }

    private func everySecond() {
        let hz = count, up = connected
        count = 0
        shared.withLock {
            $0.hz = hz
            $0.live = hz > 0
            $0.connected = up
        }
        shared.withLock { $0.steady = tracker.doubt < 0.001 }
        let astray = hz == 0 && addresses.contains(where: Self.detoured)
        shared.withLock { $0.detour = astray }
        // Only a measurement made while the glasses lay still is worth keeping.
        if tracker.settled > 0, Self.now() - biasSaved > 20 {
            biasSaved = Self.now()
            let b = tracker.bias
            tracker.settled = 0
            UserDefaults.standard.set([b.x, b.y, b.z], forKey: Self.biasKey)
            log.notice("gyro error measured at rest: \(b.x * 1000), \(b.y * 1000), \(b.z * 1000) mrad/s")
        }
        let s = snapshot
        if up != wasUp || (hz > 0) != wasLive {
            log.notice("motion connected=\(up) hz=\(hz)")
            wasUp = up
            wasLive = hz > 0
        }
        _ = s
        // Replugging leaves a dead connection behind, so start over when it goes quiet.
        // Back off while there's nothing there, so it isn't hammering the glasses.
        if hz > 0 {
            retryAfter = 4
        } else if refused, addresses.contains(where: { Self.usbLink(to: $0) != nil }) || attempt < 2 {
            connect()
        }  // the glasses are there: try their other address at once
        else if Date().timeIntervalSince(lastData) > retryAfter {
            retryAfter = min(6, retryAfter + 1)
            connect()
        }
    }
}
