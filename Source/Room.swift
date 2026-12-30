import CoreVideo
import Metal
import os
import simd

struct BrainError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}  // the shared camera link reports trouble with this

/// Your real room, painted from the Eye camera onto the inside of a big ball around you.
///
/// The camera sees the room late and only 30 times a second, so showing its picture directly would swim behind the head. Instead every
/// picture is painted where the camera was pointing when it was taken. The glasses then look at the painted room with the newest head
/// position, exactly like they look at the screens, so the two can't slide against each other.
/// The painting lives in memory only. It is never saved or sent anywhere.
final class Room: @unchecked Sendable {
    enum Mode: String, Codable, CaseIterable { case off, still, live }
    enum Stage: Equatable { case off, starting, looking(Double), done, live, failed(String) }

    /// How the camera sits in the glasses. Learned once from how its picture moves when the head turns.
    struct Eye: Codable, Equatable {
        var focal = 760.0, stretch = 1.0, lag = 0.06, turn = [0.0, 0, 0, 1], learned = false  // focal length for a picture 1280 wide; turn: camera -> sensor
        var toSensor: simd_quatd { simd_quatd(ix: turn[0], iy: turn[1], iz: turn[2], r: turn[3]) }
        /// Camera axes (y down) -> view axes (y up).
        func toView(tilt: Double) -> simd_double3x3 {
            simd_double3x3(diagonal: [1, -1, 1]) * simd_double3x3(Head.mount(tilt).inverse * toSensor)
        }
    }
    static let distance = 4.0, width = 5760, height = 1920, span = 120.0  // metres to the wall; 16 dots a degree; degrees from top to bottom

    let texture: MTLTexture
    private let device: MTLDevice, queue: MTLCommandQueue, brush: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    private let past: @Sendable (Double) -> (view: simd_double3x3, rate: Double, restarts: Int)?,
        travel: @Sendable () -> (times: [Double], travel: [SIMD3<Double>])
    private struct State {
        var mode = Mode.off, eye = Eye(), tilt = -37.5, stage = Stage.off, painted = 0, version = 0, began = 0.0, restarts = 0, front = 0.0,
            blank = true
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    var onStage: (@Sendable (Stage) -> Void)?, onLearned: (@Sendable (Eye) -> Void)?
    var stage: Stage { state.withLockUnchecked { $0.stage } }
    var version: Int { state.withLockUnchecked { $0.version } }
    var eye: Eye { state.withLockUnchecked { $0.eye } }
    /// Anything to show yet?
    var visible: Bool { state.withLockUnchecked { !$0.blank && $0.mode != .off } }

    init(
        device d: MTLDevice, queue q: MTLCommandQueue, eye: Eye,
        past: @escaping @Sendable (Double) -> (view: simd_double3x3, rate: Double, restarts: Int)?,
        travel: @escaping @Sendable () -> (times: [Double], travel: [SIMD3<Double>])
    ) throws {
        device = d
        queue = q
        self.past = past
        self.travel = travel
        let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Self.width, height: Self.height, mipmapped: false)
        t.usage = [.renderTarget, .shaderRead]
        t.storageMode = .private
        guard let x = d.makeTexture(descriptor: t) else { throw Problem("Not enough graphics memory for the room.") }
        texture = x
        let lib = try d.makeLibrary(source: Self.shader, options: nil), p = MTLRenderPipelineDescriptor()
        p.vertexFunction = lib.makeFunction(name: "whole")
        p.fragmentFunction = lib.makeFunction(name: "paint")
        let c = p.colorAttachments[0]!
        c.pixelFormat = .bgra8Unorm
        c.isBlendingEnabled = true
        c.sourceRGBBlendFactor = .one
        c.destinationRGBBlendFactor = .oneMinusSourceAlpha
        c.sourceAlphaBlendFactor = .one
        c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        brush = try d.makeRenderPipelineState(descriptor: p)
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
        state.withLockUnchecked { $0.eye = eye }
    }

    /// Starts painting afresh. `front` is where the main screen is, in degrees.
    func begin(_ m: Mode, tilt: Double, front: Double) {
        work.sync {
            wipe()
            moves = []
            before = nil
            learning = m != .off && !eye.learned
            learnFrom = 0
        }
        state.withLockUnchecked {
            $0.mode = m
            $0.tilt = tilt
            $0.front = front
            $0.painted = 0
            $0.began = 0
            $0.restarts = -1
        }
        go(m == .off ? .off : .starting)
    }
    /// A finished room is still true if head tracking hasn't been interrupted since. Then the camera isn't needed again.
    var stillGood: Bool {
        let s = state.withLockUnchecked { $0 }
        return s.mode == .still && s.stage == .done && !s.blank && past(MotionLink.now() - 0.02).map { $0.restarts == s.restarts } ?? false
    }
    /// Enough. Keeps what has been painted so far.
    func finish() { if state.withLockUnchecked({ $0.mode == .still }) { go(.done) } }
    func fail(_ s: String) { if state.withLockUnchecked({ $0.mode != .off && $0.stage != .done }) { go(.failed(s)) } }
    private func go(_ s: Stage) {
        if state.withLockUnchecked({
            let c = $0.stage != s
            $0.stage = s
            return c
        }) {
            onStage?(s)
        }
    }
    private func wipe() {
        seen = [Bool](repeating: false, count: Self.across * Self.down)
        light = [Float](repeating: 0, count: Self.across * Self.down)
        gain = 1
        guard let b = queue.makeCommandBuffer() else { return }
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].texture = texture
        p.colorAttachments[0].loadAction = .clear
        p.colorAttachments[0].storeAction = .store
        p.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        b.makeRenderCommandEncoder(descriptor: p)?.endEncoding()
        b.commit()
        state.withLockUnchecked {
            $0.version += 1
            $0.blank = true
        }
    }

    private let work = DispatchQueue(label: "room", qos: .userInitiated)
    private let busy = OSAllocatedUnfairLock(initialState: false)
    var painting: Bool { busy.withLock { $0 } }
    /// A new camera picture. If the last one is still being painted, this one is skipped.
    func add(_ image: CVPixelBuffer, at time: Double) {
        guard state.withLockUnchecked({ $0.mode != .off && $0.stage != .done }),
            !busy.withLock({
                let b = $0
                $0 = true
                return b
            })
        else { return }
        nonisolated(unsafe) let i = image
        work.async { [self] in
            autoreleasepool { paint(i, time) }
            busy.withLock { $0 = false }
        }
    }

    // Everything below runs on `work`.
    private struct Brush {
        var toCam: simd_float3x3, eye: SIMD3<Float>, focal: SIMD2<Float>, distance: Float, strength: Float, gain: Float, span: Float
    }
    private static let across = 120, down = 40  // 3° squares, to know what has been seen and how bright it was
    private var seen: [Bool] = [], light: [Float] = [], gain: Float = 1

    private func paint(_ image: CVPixelBuffer, _ time: Double) {
        let s = state.withLockUnchecked { $0 }
        guard s.mode != .off, s.stage != .done else { return }
        if learning { learn(image, time) }
        let w = Double(CVPixelBufferGetWidth(image)), h = Double(CVPixelBufferGetHeight(image))
        guard w > 0, let p = past(time - s.eye.lag) else { return }
        // Directions from before a break in head tracking no longer fit the ones after it.
        if s.restarts != p.restarts {
            if s.restarts >= 0 { wipe() }
            state.withLockUnchecked { $0.restarts = p.restarts }
        }
        // Fast turns smear the picture. The room that is already painted stays, so nothing goes missing.
        guard p.rate < (s.mode == .live ? 1.6 : 0.7) else { return }
        guard let cache else { return }
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .bgra8Unorm, Int(w), Int(h), 0, &t)
        guard let t, let picture = CVMetalTextureGetTexture(t) else { return }
        let look = Look(m: p.view, neck: true), toCam = s.eye.toView(tilt: s.tilt).transpose * p.view,
            f = SIMD2(s.eye.focal / 1280, s.eye.focal * s.eye.stretch / 1280 * w / h)
        balance(image, toCam, look.eye, f)
        var b = Brush(
            toCam: simd_float3x3(SIMD3<Float>(toCam[0]), SIMD3<Float>(toCam[1]), SIMD3<Float>(toCam[2])), eye: SIMD3<Float>(look.eye),
            focal: SIMD2<Float>(f), distance: Float(Self.distance), strength: s.mode == .live ? 1 : 0.3, gain: gain,
            span: Float(Self.span * .pi / 180))
        guard let c = queue.makeCommandBuffer() else { return }
        let r = MTLRenderPassDescriptor()
        r.colorAttachments[0].texture = texture
        r.colorAttachments[0].loadAction = .load
        r.colorAttachments[0].storeAction = .store
        guard let e = c.makeRenderCommandEncoder(descriptor: r) else { return }
        e.setRenderPipelineState(brush)
        e.setFragmentBytes(&b, length: MemoryLayout<Brush>.stride, index: 0)
        e.setFragmentTexture(picture, index: 0)
        // Only the part of the ball the camera can see is touched.
        let middle = HeadView.angles(toCam), high = abs(middle.pitch) > 28,
            half = high ? Self.width / 2 : Int(56.0 / 360 * Double(Self.width)), x = Int((middle.yaw / 360 + 0.5) * Double(Self.width))
        for from in high ? [0] : [x - half - Self.width, x - half, x - half + Self.width] {
            let a = max(0, from), z = min(Self.width, from + half * 2)
            guard z > a else { continue }
            let top = max(0, Int((0.5 - (middle.pitch + 42) / Self.span) * Double(Self.height))),
                end = min(Self.height, Int((0.5 - (middle.pitch - 42) / Self.span) * Double(Self.height)))
            guard end > top else { continue }
            e.setScissorRect(MTLScissorRect(x: a, y: top, width: z - a, height: end - top))
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        e.endEncoding()
        nonisolated(unsafe) let keep = (image, t)
        c.addCompletedHandler { _ in _ = keep }
        c.commit()
        let first = state.withLockUnchecked { q -> Bool in
            q.painted += 1
            q.version += 1
            q.blank = false
            if q.began == 0 { q.began = time }
            return q.painted == 1
        }
        if s.mode == .live { go(.live) } else if first || s.painted % 5 == 0 { progress(time) }
    }
    /// The camera brightens and darkens by itself. Matching each picture to what is already painted hides the seams.
    private func balance(_ image: CVPixelBuffer, _ toCam: simd_double3x3, _ eye: SIMD3<Double>, _ f: SIMD2<Double>) {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let p = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return }
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image), row = CVPixelBufferGetBytesPerRow(image)
        var found: [(Int, Float)] = [], ratio: [Float] = []
        for y in 0..<Self.down {
            let b = (0.5 - (Double(y) + 0.5) / Double(Self.down)) * Self.span * .pi / 180
            for x in 0..<Self.across {
                let a = ((Double(x) + 0.5) / Double(Self.across) - 0.5) * 2 * .pi
                let c = toCam * (SIMD3(sin(a) * cos(b), sin(b), cos(a) * cos(b)) * Self.distance - eye)
                guard c.z > 0.5 else { continue }
                let u = 0.5 + c.x / c.z * f.x, v = 0.5 + c.y / c.z * f.y
                guard u > 0.08, u < 0.92, v > 0.08, v < 0.92 else { continue }
                var sum: Float = 0
                for (dx, dy) in [(0, 0), (-9, -5), (9, 5), (-5, 9), (5, -9)] {
                    let q = p + (Int(v * Double(h)) + dy) * row + (Int(u * Double(w)) + dx) * 4
                    sum += Float(q[0]) + Float(q[1]) * 2 + Float(q[2])
                }
                let l = sum / 20, i = y * Self.across + x
                found.append((i, l))
                if seen[i], l > 6, light[i] > 6, l < 245 { ratio.append(light[i] / l) }
            }
        }
        if ratio.count > 12 {
            ratio.sort()
            gain += (max(0.5, min(2, ratio[ratio.count / 2])) - gain) * 0.5
            gain += (1 - gain) * 0.02
        } else if !seen.contains(true) {
            gain = 1
        }
        for (i, l) in found {
            light[i] = seen[i] ? light[i] * 0.8 + l * gain * 0.2 : l * gain
            seen[i] = true
        }
    }
    /// Done once the part around the screens has been seen.
    private func progress(_ time: Double) {
        let s = state.withLockUnchecked { $0 }
        var got = 0, all = 0
        for y in 0..<Self.down {
            let b = (0.5 - (Double(y) + 0.5) / Double(Self.down)) * Self.span
            guard abs(b) < 27 else { continue }
            for x in 0..<Self.across {
                let a = ((Double(x) + 0.5) / Double(Self.across) - 0.5) * 360
                guard abs(Place.wrap(a - s.front)) < 75 else { continue }
                all += 1
                if seen[y * Self.across + x] { got += 1 }
            }
        }
        let part = Double(got) / Double(max(1, all))
        go(part > 0.96 && !learning && s.painted > 60 ? .done : .looking(min(0.99, part)))
    }

    // MARK: Learning how the camera sits

    private var learning = false, learnFrom = 0.0, moves: [Calibrator.Move] = [], before: (time: Double, patch: Patch)?
    static func patch(_ image: CVPixelBuffer) -> Patch? {
        let step = 4, w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image), pw = w * 2 / 5 / step, ph = h * 2 / 5 / step,
            x = (w - pw * step) / 2, y = (h - ph * step) / 2
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let p = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(image)
        var o = Patch(width: pw, height: ph, pixels: [])
        o.pixels.reserveCapacity(pw * ph)
        for j in 0..<ph {
            for i in 0..<pw {
                var n = 0
                for b in 0..<step {
                    let q = p + (y + j * step + b) * row + (x + i * step) * 4 + 1
                    for a in 0..<step { n += Int(q[a * 4]) }
                }
                o.pixels.append(Float(n) / Float(step * step))
            }
        }
        return o
    }
    private func learn(_ image: CVPixelBuffer, _ time: Double) {
        guard let p = Self.patch(image) else { return }
        if learnFrom == 0 { learnFrom = time }
        if let b = before, time > b.time, time - b.time < 0.1, let s = p.shift(since: b.patch) {
            moves.append(.init(from: b.time, to: time, shift: s * 4))
        }
        before = (time, p)
        guard time - learnFrom > 12, moves.count >= 200 else { return }
        let t = travel(), k = 1280 / Double(CVPixelBufferGetWidth(image)),
            r = Calibrator.solve(moves, times: t.times, travel: t.travel, patchSize: SIMD2(Double(p.width * 4), Double(p.height * 4)))
        let tilt = state.withLockUnchecked { $0.tilt }
        if case .success(let f) = r, (550...1000).contains(f.fit.focal * k), (0...0.25).contains(f.fit.lag),
            (Head.mount(tilt).inverse * f.fit.toSensor).angle < 0.3
        {
            // Turning the head also carries the camera a few centimetres, which looks like a slightly longer lens.
            // The eyes are also above the neck, so leaning shifts the picture too, which looks like a camera pointing slightly off.
            let q = f.fit.toSensor * simd_quatd(angle: -atan(Look.neck.y / Self.distance), axis: [1, 0, 0]),
                swing = 1 + Look.neck.z / Self.distance,
                e = Eye(
                    focal: f.fit.focal * k / swing, stretch: f.fit.stretch, lag: f.fit.lag, turn: [q.imag.x, q.imag.y, q.imag.z, q.real],
                    learned: true)
            Diary.note(String(format: "camera learned: focal %.0f, %.0f ms late, match %.2f", e.focal, e.lag * 1000, f.match))
            learning = false
            moves = []
            wipe()
            state.withLockUnchecked {
                $0.eye = e
                $0.painted = 0
            }
            onLearned?(e)  // paint again, now that it's known where the camera points
        } else {
            learnFrom = time - 6
            moves.removeFirst(min(moves.count, 120))
            tries += 1  // look at six more seconds
            if tries == 1 { Diary.note("camera not learned yet: \(String(describing: r).prefix(90))") }
            if tries > 8 {
                learning = false
                tries = 0
                Diary.note("camera couldn't be learned this time, using the usual numbers")
            }
        }
    }
    private var tries = 0

    static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Brush { float3x3 toCam; float3 eye; float2 focal; float distance, strength, gain, span; };
        struct V { float4 at [[position]]; float2 uv; };
        vertex V whole(uint i [[vertex_id]]) { float2 k = float2((i << 1) & 2, i & 2); V v; v.at = float4(k * 2 - 1, 0, 1); v.uv = float2(k.x, 1 - k.y); return v; }
        constexpr sampler smooth_(filter::linear, address::clamp_to_edge);
        fragment float4 paint(V v [[stage_in]], texture2d<float> t [[texture(0)]], constant Brush& b [[buffer(0)]]) {
            float a = (v.uv.x - 0.5) * 2 * M_PI_F, p = (0.5 - v.uv.y) * b.span;
            float3 c = b.toCam * (float3(sin(a) * cos(p), sin(p), cos(a) * cos(p)) * b.distance - b.eye);
            if (c.z < 0.2) discard_fragment();
            float2 q = 0.5 + c.xy / c.z * b.focal, d = min(q, 1 - q);
            float w = smoothstep(0.0, 0.12, min(d.x, d.y)) * b.strength;      // fades out towards the picture's edges, so pictures melt together
            if (w <= 0) discard_fragment();
            return float4(saturate(t.sample(smooth_, q).rgb * b.gain) * w, w);
        }
        """
}
