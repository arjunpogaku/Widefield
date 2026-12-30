import CoreMedia
import Foundation
import Network
import VideoToolbox

// The Eye camera over the glasses' USB network link, which is the only way an iPhone can reach it.
// Message layout and the two orders come from nikryden/Screen-XREAL-1S and Skarian/one-xr (both MIT), tested there on an XREAL 1S.

enum EyeWire {
    /// The only two things this app can ever send to the glasses. Unknown orders can hang them, so there is no way to send a number that isn't here.
    enum Order: UInt16 { case cameraOn = 0x2781, cameraOff = 0x2782 }
    static let video: UInt16 = 0x2785, preface = 97

    static func request(_ o: Order, id: UInt32) -> Data {
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } }
        put(o.rawValue)
        put(UInt32(6))
        put(id | 0x8000_0000)
        d.append(contentsOf: [0x1A, 0x00])
        return d
    }
    /// Reply: the same id, then 22 00, or 22 02 08 <status> where 0 means fine.
    static func accepted(_ body: [UInt8], id: UInt32) -> Bool? {
        guard body.count >= 6, body[0..<4].reduce(UInt32(0), { $0 << 8 | UInt32($1) }) & 0x7FFF_FFFF == id else { return nil }
        let r = Array(body[4...])
        if r != [0x22, 0x00], r != [0x22, 0x02, 0x08, 0x00] {
            log.notice("glasses said no: \(r.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " "), privacy: .public)")
            return false
        }
        return true
    }
    /// Cuts the stream into messages: 2 bytes kind, 4 bytes length, then the body.
    struct Splitter {
        private var held: [UInt8] = []
        mutating func add(_ d: Data) throws -> [(kind: UInt16, body: [UInt8])] {
            held += d
            var out: [(UInt16, [UInt8])] = [], at = 0
            while held.count - at >= 6 {
                let n = held[(at + 2)..<(at + 6)].reduce(0) { $0 << 8 | Int($1) }
                guard n <= 8_000_000 else { throw BrainError("The camera's data didn't make sense.") }
                guard held.count - at - 6 >= n else { break }
                out.append((UInt16(held[at]) << 8 | UInt16(held[at + 1]), Array(held[(at + 6)..<(at + 6 + n)])))
                at += 6 + n
            }
            held.removeFirst(at)
            return out
        }
    }
}

/// Turns the camera's HEVC video into pictures.
final class EyeDecoder: @unchecked Sendable {
    private var format: CMVideoFormatDescription?, sets: [UInt8: [UInt8]] = [:], session: VTDecompressionSession?, software = false,
        started = false
    private let lock = NSLock()
    private var newest: CVPixelBuffer?, made = 0
    var count: Int { lock.withLock { made } }
    /// Video that came in since the last look, for the log.
    func arrived() -> Int {
        lock.withLock {
            let b = bytes
            bytes = 0
            return b
        }
    }
    private var bytes = 0, recent: [(CVPixelBuffer, Double)] = []
    /// The clearest of the last few pictures. Heads move, so any single picture may be smeared.
    func clearest() -> (CVPixelBuffer, Double)? { lock.withLock { recent }.map { ($0, Self.crisp($0.0)) }.max { $0.1 < $1.1 }?.0 ?? raw() }
    /// How much fine detail a picture has, from a grid of points over the middle of it.
    static func crisp(_ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let p = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let row = CVPixelBufferGetBytesPerRow(b), w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        var sum = 0, n = 0
        for y in stride(from: h / 8, to: h * 7 / 8, by: 6) {
            let q = p + y * row + 1
            for x in stride(from: w / 8, to: w * 7 / 8, by: 3) {
                let i = x * 4, d = 2 * Int(q[i]) - Int(q[i - 8]) - Int(q[i + 8])
                sum += d * d
                n += 1
            }
        }
        return Double(sum) / Double(max(1, n))
    }
    /// How bright the picture is, 0 to 255.
    static func light(_ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let p = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else { return 128 }
        let row = CVPixelBufferGetBytesPerRow(b)
        var sum = 0, n = 0
        for y in stride(from: 0, to: CVPixelBufferGetHeight(b), by: 24) {
            for x in stride(from: 0, to: CVPixelBufferGetWidth(b), by: 24) {
                sum += Int(p[y * row + x * 4 + 1])
                n += 1
            }
        }
        return Double(sum) / Double(max(1, n))
    }
    static func image(_ b: CVPixelBuffer) -> CGImage? {
        var i: CGImage?
        VTCreateCGImageFromCVPixelBuffer(b, options: nil, imageOut: &i)
        return i
    }
    /// Each new picture, for the view on the glasses.
    var onPicture: ((CVPixelBuffer, Double) -> Void)? {
        get { lock.withLock { show } }
        set { lock.withLock { show = newValue } }
    }
    private var show: ((CVPixelBuffer, Double) -> Void)?, stamp = 0.0
    /// The newest picture and when it came. Pictures leave the camera evenly but arrive a little unevenly, so the times are evened out.
    func raw() -> (CVPixelBuffer, Double)? { lock.withLock { newest.map { ($0, stamp) } } }
    func latest() -> (CGImage, Double)? {
        guard let (b, t) = lock.withLock({ newest.map { ($0, stamp) } }) else { return nil }
        var i: CGImage?
        VTCreateCGImageFromCVPixelBuffer(b, options: nil, imageOut: &i)
        return i.map { ($0, t) }
    }
    /// The newest picture. Made without the graphics chip, which iOS doesn't allow in the background.
    func picture() -> CGImage? {
        guard let b = lock.withLock({ newest }) else { return nil }
        var i: CGImage?
        VTCreateCGImageFromCVPixelBuffer(b, options: nil, imageOut: &i)
        return i
    }

    /// One picture's worth of video, with start codes. False until a whole picture has come.
    func add(_ v: ArraySlice<UInt8>) -> Bool {
        lock.withLock { bytes += v.count }
        var parts: [ArraySlice<UInt8>] = [], from = -1, i = v.startIndex
        while i + 2 < v.endIndex {
            if v[i + 2] > 1 {
                i += 3
                continue
            }
            if v[i] == 0, v[i + 1] == 0, v[i + 2] == 1 {
                if from >= 0 { parts.append(v[from..<(i > from && v[i - 1] == 0 ? i - 1 : i)]) }
                from = i + 3
                i += 3
            } else {
                i += 1
            }
        }
        if from >= 0 { parts.append(v[from..<v.endIndex]) }
        var data: [UInt8] = [], key = false
        for p in parts where p.count > 2 {
            let kind = p[p.startIndex] >> 1 & 0x3F
            if 32...34 ~= kind {
                if sets[kind] != Array(p) {
                    sets[kind] = Array(p)
                    format = nil
                }
            } else if kind < 32 {
                if 16...21 ~= kind { key = true }
                withUnsafeBytes(of: UInt32(p.count).bigEndian) { data += $0 }
                data += p
            }
        }
        if format == nil, let a = sets[32], let b = sets[33], let c = sets[34] {
            a.withUnsafeBufferPointer { a in
                b.withUnsafeBufferPointer { b in
                    c.withUnsafeBufferPointer { c in
                        _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: nil, parameterSetCount: 3, parameterSetPointers: [a.baseAddress!, b.baseAddress!, c.baseAddress!],
                            parameterSetSizes: [a.count, b.count, c.count], nalUnitHeaderLength: 4, extensions: nil,
                            formatDescriptionOut: &format)
                    }
                }
            }
            close()
        }
        if key { started = true }
        guard started, let format, !data.isEmpty else { return false }  // can't begin in the middle
        var block: CMBlockBuffer?, sample: CMSampleBuffer?, size = data.count
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block
        else { return false }
        CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: size)
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample else { return false }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let f = a.first {
            f[kCMSampleAttachmentKey_DisplayImmediately] = true
            if !key { f[kCMSampleAttachmentKey_NotSync] = true }
        }
        decode(sample, format, key)
        return true
    }
    private func decode(_ s: CMSampleBuffer, _ f: CMVideoFormatDescription, _ key: Bool) {
        if session == nil {
            guard key else { return }
            let spec = software ? [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false] as CFDictionary : nil
            let r = VTDecompressionSessionCreate(
                allocator: nil, formatDescription: f, decoderSpecification: spec,
                imageBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferMetalCompatibilityKey: true,
                    kCVPixelBufferIOSurfacePropertiesKey: [:],
                ] as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
            if r != noErr {
                log.error("eye decoder: \(r), software=\(self.software)")
                software.toggle()
                session = nil
                return
            }
        }
        guard let session else { return }
        let r = VTDecompressionSessionDecodeFrame(session, sampleBuffer: s, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            guard let self, status == noErr, let image else { return }
            let now = MotionLink.now()
            let (f, t) = self.lock.withLock {
                let next = self.stamp + 1.0 / 30
                self.stamp = abs(now - next) > 0.12 ? now : next + (now - next) * 0.1
                self.newest = image
                self.made += 1
                self.recent.append((image, self.stamp))
                if self.recent.count > 8 { self.recent.removeFirst() }
                return (self.show, self.stamp)
            }
            f?(image, t)
        }
        // iOS can take the video chip away when the app leaves the screen. Then use the processor from the next full picture on.
        if r != noErr {
            log.error("eye decode: \(r)")
            software = true
            close()
        }
    }
    private func close() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
    }
    func reset() {
        close()
        started = false
        sets = [:]
        format = nil
        lock.withLock {
            newest = nil
            recent = []
            made = 0
        }
    }
}

/// They took the order and said nothing. More orders won't help, only a replug does.
struct Stuck: LocalizedError { var errorDescription: String? { "The glasses stopped answering. Unplug them and plug them back in." } }
struct Refused: LocalizedError {
    var errorDescription: String? { "The glasses said no. The Eye may be busy as a webcam: unplug them, plug them back in, and try again." }
}

/// Turns the Eye on only while someone wants it, and always turns it off again.
actor EyeLink {
    enum State: Equatable { case off, starting, live, failed(String) }
    enum Reason { case look, view, labels, coach }
    static let shared = EyeLink()
    /// How long the camera stays on after a question. Switching it on and off a lot is slow, and once came just before the glasses stopped answering.
    nonisolated(unsafe) static var linger = 60.0
    /// How often to try before giving up, and whether to send "off" before "on" in case an earlier app crashed. Every order counts: many in a short time came just before the glasses stopped answering, twice.
    nonisolated(unsafe) static var tries = 3, offFirst = true
    nonisolated(unsafe) static var addresses = ["169.254.2.1", "169.254.1.1"], videoPort: UInt16 = 52995, controlPort: UInt16 = 52999
    nonisolated let decoder = EyeDecoder()
    nonisolated(unsafe) var onState: (@Sendable (State) -> Void)?
    private(set) var state = State.off {
        didSet {
            if state != oldValue {
                log.notice("eye: \(String(describing: self.state), privacy: .public)")
                onState?(state)
            }
        }
    }
    private var reasons: Set<Reason> = [], running = false, failures = 0, id: UInt32 = 0, release: Task<Void, Never>?
    private(set) var orders: [EyeWire.Order] = []
    private var lastWay: Wire.Way?
    nonisolated(unsafe) static var onlyWay: String?  // for tests
    /// How each attempt to connect went.
    nonisolated(unsafe) var onNote: (@Sendable (String) -> Void)?

    func want(_ r: Reason, _ on: Bool) {
        if on { reasons.insert(r) } else { reasons.remove(r) }
        if on, !running, failures < Self.tries {
            running = true
            Task { await run() }
        }
    }
    /// After a replug, or when you ask, it may try again.
    func forgive() {
        failures = 0
        if !running {
            state = .off
            if !reasons.isEmpty {
                running = true
                Task { await run() }
            }
        }
    }

    /// What the camera sees now. Starts it if needed, and keeps it on briefly in case there's another question.
    func look(patience: Double = 5) async -> CGImage? {
        release?.cancel()
        want(.look, true)
        let end = Date().addingTimeInterval(patience)
        // The first few pictures are dark while the camera gets used to the light.
        while decoder.count < 12, Date() < end, running { try? await Task.sleep(for: .milliseconds(40)) }
        let i = decoder.clearest().flatMap { EyeDecoder.image($0.0) }
        release = Task {
            try? await Task.sleep(for: .seconds(Self.linger))
            if !Task.isCancelled { want(.look, false) }
        }
        return i
    }

    private func run() async {
        while !reasons.isEmpty, failures < Self.tries {
            state = .starting
            decoder.reset()
            do {
                try await session()
                failures = 0
                state = .off
            } catch {
                failures = error is Refused || error is Stuck ? Self.tries : failures + 1  // a clear no is a no: don't keep asking
                state = .failed((error as? LocalizedError)?.errorDescription ?? "The camera link broke.")
                log.error("eye link: \(String(describing: error), privacy: .public)")
                if failures < Self.tries { try? await Task.sleep(for: .seconds(1.5 * Double(failures))) }
            }
        }
        decoder.reset()
        running = false
        if failures == 0 { state = .off }
    }
    private func session() async throws {
        // Listen for the video before asking for it.
        var address = "", video: Wire?
        var ways = Wire.Way.allCases
        if let w = Self.onlyWay.flatMap(Wire.Way.init) ?? lastWay { ways = [w] + (Self.onlyWay == nil ? ways.filter { $0 != w } : []) }
        let near = Self.addresses.filter { MotionLink.usbLink(to: $0) != nil }
        var way = Wire.Way.socket, barred = false, notes: [String] = []
        search: for a in near.isEmpty ? Self.addresses : near {
            for w in ways {
                do {
                    video = try await Wire(a, Self.videoPort, w)
                    address = a
                    way = w
                    lastWay = w
                    notes.append("\(a) \(w): ok")
                    break search
                } catch {
                    if error is Barred { barred = true }
                    notes.append(
                        "\(a) via \(MotionLink.usbLink(to: a) ?? "?") \(w): \((error as? BrainError)?.errorDescription ?? "\(error)")")
                }
            }
        }
        onNote?(notes.joined(separator: "; "))
        guard let video else {
            if barred { throw Barred() }
            throw BrainError("I can't reach the camera. Is the Eye attached, and Ethernet on in the glasses' menu?")
        }
        defer { video.close() }
        let control = try await Wire(address, Self.controlPort, way)
        defer { control.close() }
        // An app that crashed may have left it on. Turning it off first is always allowed.
        if Self.offFirst { do { _ = try await order(.cameraOff, control) } catch is Stuck { throw Stuck() } catch {} }
        do {
            guard try await order(.cameraOn, control) else { throw Refused() }
            var cut = EyeWire.Splitter()
            while !reasons.isEmpty {
                for m in try cut.add(try await video.read(within: 4)) where m.kind == EyeWire.video && m.body.count > EyeWire.preface + 4 {
                    if decoder.add(m.body[EyeWire.preface...]) { state = .live }
                }
            }
        } catch {
            if !(error is Stuck) { _ = try? await order(.cameraOff, control) }
            throw error
        }
        _ = try? await order(.cameraOff, control)
    }
    private func order(_ o: EyeWire.Order, _ w: Wire) async throws -> Bool {
        id += 1
        let mine = id
        orders.append(o)
        try await w.send(EyeWire.request(o, id: mine))
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            let d: Data
            do { d = try await w.read(within: 3) } catch { throw Stuck() }
            for m in try w.cut(d) where m.kind == o.rawValue { if let ok = EyeWire.accepted(m.body, id: mine) { return ok } }
        }  // the glasses also send news of their own
        throw Stuck()
    }
}

/// One connection to the glasses, never over Wi-Fi. There are two ways to open one, and iPhones may only allow one of them.
final class Wire: @unchecked Sendable {
    enum Way: String, CaseIterable { case socket, network }
    private let c: NWConnection?, fd: Int32
    private var splitter = EyeWire.Splitter()
    private static let q = DispatchQueue(label: "eye.wire"), io = DispatchQueue(label: "eye.io", attributes: .concurrent)
    func cut(_ d: Data) throws -> [(kind: UInt16, body: [UInt8])] { try splitter.add(d) }
    private let lock = NSLock()
    private var closed = false
    init(_ host: String, _ port: UInt16, _ way: Way) async throws {
        if way == .socket {
            c = nil
            fd = try await Self.dial(host, port)
            return
        }
        fd = -1
        let c = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: MotionLink.overUSB(to: host))
        self.c = c
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            nonisolated(unsafe) var done = false
            @Sendable func end(_ r: Result<Void, Error>) {
                guard !done else { return }
                done = true
                if case .failure = r { c.cancel() }
                k.resume(with: r)
            }
            c.stateUpdateHandler = { s in
                switch s {
                case .ready: end(.success(()))
                case .waiting(let e), .failed(let e): end(.failure(c.currentPath?.unsatisfiedReason == .localNetworkDenied ? Barred() : e))
                default: break
                }
            }
            c.start(queue: Self.q)
            Self.q.asyncAfter(deadline: .now() + 2) { end(.failure(BrainError("no answer"))) }
        }
        c.stateUpdateHandler = nil
    }
    /// A plain socket tied to the glasses' own link.
    private static func dial(_ host: String, _ port: UInt16) async throws -> Int32 {
        try await withCheckedThrowingContinuation { k in
            io.async {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                func fail(_ e: Int32) {
                    Darwin.close(fd)
                    k.resume(throwing: e == EPERM ? Barred() : BrainError(String(cString: strerror(e))))
                }
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
                if let name = MotionLink.usbLink(to: host) {
                    var n = Int32(if_nametoindex(name))
                    guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &n, 4) == 0 else { return fail(errno) }
                }
                var a = sockaddr_in()
                a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                a.sin_family = sa_family_t(AF_INET)
                a.sin_port = port.bigEndian
                inet_pton(AF_INET, host, &a.sin_addr)
                _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                let r = withUnsafePointer(to: &a) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                if r != 0 {
                    guard errno == EINPROGRESS else { return fail(errno) }
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    guard poll(&p, 1, 2000) > 0 else { return fail(ETIMEDOUT) }
                    var e: Int32 = 0, n = socklen_t(4)
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &n)
                    guard e == 0 else { return fail(e) }
                }
                k.resume(returning: fd)
            }
        }
    }
    func send(_ d: Data) async throws {
        guard let c else {
            var sent = 0
            let b = [UInt8](d)
            while sent < b.count {
                let n = lock.withLock { closed ? -1 : b[sent...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) } }
                if n > 0 {
                    sent += n
                } else if n < 0, errno == EAGAIN {
                    try await Task.sleep(for: .milliseconds(5))
                } else {
                    throw BrainError("The camera link broke.")
                }
            }
            return
        }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: d, completion: .contentProcessed { e in if let e { k.resume(throwing: e) } else { k.resume() } })
        }
    }
    func read(within s: Double) async throws -> Data {
        guard let c else {
            return try await withCheckedThrowingContinuation { k in
                Self.io.async { [self] in
                    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    guard poll(&p, 1, Int32(s * 1000)) > 0 else {
                        k.resume(throwing: BrainError("The camera's picture stopped."))
                        return
                    }
                    var b = [UInt8](repeating: 0, count: 262_144)
                    let n = lock.withLock { closed ? 0 : recv(fd, &b, b.count, 0) }
                    if n > 0 { k.resume(returning: Data(b[..<n])) } else { k.resume(throwing: BrainError("The camera's picture stopped.")) }
                }
            }
        }
        let late = DispatchWorkItem { c.cancel() }
        Self.q.asyncAfter(deadline: .now() + s, execute: late)
        defer { late.cancel() }
        return try await withCheckedThrowingContinuation { k in
            c.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { d, _, _, e in
                if let d, !d.isEmpty {
                    k.resume(returning: d)
                } else {
                    k.resume(throwing: e ?? BrainError("The camera's picture stopped."))
                }
            }
        }
    }
    func close() {
        if let c {
            c.cancel()
        } else {
            lock.withLock {
                if !closed {
                    closed = true
                    Darwin.close(fd)
                }
            }
        }
    }
    deinit { if c == nil, !closed { Darwin.close(fd) } }
}
/// iOS keeps apps off the local network until you say yes.
struct Barred: LocalizedError { var errorDescription: String? { "iOS is blocking the camera link. Allow Local Network." } }
