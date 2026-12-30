import AppKit
import Metal
import QuartzCore
import os
import simd

/// Draws the screens in the room, on its own thread, straight to the glasses.
final class Renderer: NSObject, @unchecked Sendable {
    struct Pane {
        let capture: Capture, bounds: CGRect
        var place: Place, size: CGSize, held = false, dark = false
    }  // size in window points, which are pixels at life-size
    struct Pointer { var image: MTLTexture?, size = CGSize.zero, hot = CGPoint.zero }
    struct Setup {
        var panes: [Pane] = [], diagonal = 57.0, extraDelay = 0.012, pointer = Pointer(), brightness = 1.0, aim: MTLTexture?
        var swing = 0.0, lift = 0.0  // where the main screen is in the room, degrees right and up. Changing them makes all the screens glide there.
        var held: Int?  // the screen that is moving along with your eyes
        var pointerScale = 1.0, pulse = 0.0  // when the pointer was last brought to you, for the ring around it
        var room: Room?, roomLight = 0.45, note: Note?
        var reading = Reading.off, sharp = 0.35, zoom = 2.0, steady = 0.0, card: MTLTexture?
    }  // card: a test picture, shown dot for dot
    /// The screen with the pointer fills the glasses and doesn't move with the head: `whole` shows all of it, `close` shows part of it with `zoom` glasses dots to a point. At exactly 2, every dot is as macOS drew it.
    enum Reading { case off, whole, close }
    struct Note { let image: MTLTexture, size: CGSize }
    struct Stats {
        var frames = 0, missed = 0, crowded = 0, slow = 0, repeated = 0, worst = 0.0, work = 0.0, gpu = 0.0, ahead = 0.0, turned = 0.0,
            rested = 0
    }
    private struct State {
        var setup = Setup(), stats = Stats(), beating = false, ready: Int?, onScreen: Int?, next = (tick: 0.0, step: 1.0 / 60),
            lastDrawn = 0.0, lastGlide = 0.0, total = 0, look = Look.still, live = false, changes = 0, swing = 0.0, lift = 0.0,
            settle = false, heldAt: (yaw: Double, pitch: Double)?, resting = false, reader: CGDirectDisplayID?, corner = CGPoint.zero
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private var frames: [(surface: IOSurface, texture: MTLTexture)] = [], nextFrame = 0
    private let side = DispatchQueue(label: "beat", qos: .userInteractive)
    /// `screen` shows our frames. `layer` is a speck in the corner that only keeps time.
    let screen = CALayer(), layer = CAMetalLayer(), device: MTLDevice
    let queue: MTLCommandQueue
    private let pane: MTLRenderPipelineState, sprite: MTLRenderPipelineState, wall: MTLRenderPipelineState, shade: MTLRenderPipelineState,
        ring: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?, textures: [CGDirectDisplayID: (number: Int, texture: MTLTexture, keep: CVMetalTexture)] = [:]
    private var link: CADisplayLink?, thread: Thread?, drawing: Thread?, hz = 60
    /// Room -> view at a moment, or nil while there is no head tracking.
    let head: @Sendable (Double) -> simd_double3x3?
    private let steady = Steady()
    private func view(at t: Double, _ s: Setup) -> simd_double3x3? { head(t).map { steady.hold($0, at: t, slack: s.steady) } }

    var setup: Setup {
        get { state.withLockUnchecked { $0.setup } }
        set { change { $0 = newValue } }
    }
    func change(_ f: (inout Setup) -> Void) {
        state.withLockUnchecked {
            f(&$0.setup)
            $0.changes += 1
        }
    }
    /// Where the screens are right now, while they may still be gliding.
    var shown: (swing: Double, lift: Double) { state.withLockUnchecked { ($0.swing, $0.lift) } }
    var heldAt: (yaw: Double, pitch: Double)? { state.withLockUnchecked { $0.heldAt } }
    var readerCorner: CGPoint { state.withLockUnchecked { $0.corner } }
    /// No gliding: the first time, or when nothing should be seen to move.
    func jump() {
        state.withLockUnchecked {
            $0.swing = $0.setup.swing
            $0.lift = $0.setup.lift
            $0.changes += 1
        }
    }
    func takeStats() -> Stats {
        state.withLockUnchecked { s in
            defer { s.stats = Stats() }
            return s.stats
        }
    }
    var look: Look { state.withLockUnchecked { $0.look } }
    var live: Bool { state.withLockUnchecked { $0.live } }
    init(head: @escaping @Sendable (Double) -> simd_double3x3?) throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw Problem("No graphics chip found.") }
        device = d
        queue = q
        self.head = head
        let lib = try d.makeLibrary(source: Self.shader, options: nil)
        func pipe(_ f: String) throws -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: f == "wall" ? "whole" : f == "shade" ? "around" : "corner")
            p.fragmentFunction = lib.makeFunction(name: f)
            let c = p.colorAttachments[0]!
            c.pixelFormat = .bgra8Unorm
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.sourceAlphaBlendFactor = .one
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try d.makeRenderPipelineState(descriptor: p)
        }
        pane = try pipe("pane")
        sprite = try pipe("sprite")
        wall = try pipe("wall")
        shade = try pipe("shade")
        ring = try pipe("ring")
        super.init()
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
        layer.device = d
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    }
    /// Called often from the main thread. Now and then macOS stops asking for pictures after screens change; starting again fixes it.
    private var seenShown = -1, seenAt = 0.0
    private(set) var restarts = 0
    func keepAlive() {
        guard link != nil else { return }
        let n = state.withLockUnchecked { $0.total }, now = CACurrentMediaTime()
        if n != seenShown {
            seenShown = n
            seenAt = now
        } else if now - seenAt > 0.4 {
            restarts += 1
            Diary.note(String(format: "the picture stood still for %.1f s, started it again", now - seenAt))
            seenAt = now
            start(size: full, hz: hz, view: view)
        }
    }
    private weak var view: NSView?
    private(set) var full = CGSize.zero
    func attach(to v: NSView) {
        let root = CALayer()
        root.backgroundColor = .black
        v.layer = root
        v.wantsLayer = true
        screen.frame = v.bounds
        screen.contentsGravity = .resize
        screen.isOpaque = true
        screen.magnificationFilter = .nearest
        root.addSublayer(screen)
        layer.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        root.addSublayer(layer)
    }
    func start(size: CGSize, hz: Int, view v: NSView?) {
        stop()
        layer.drawableSize = CGSize(width: 2, height: 2)
        full = size
        makeFrames(size)
        self.hz = hz
        view = v
        seenShown = -1
        seenAt = CACurrentMediaTime()
        let range = CAFrameRateRange(minimum: Float(min(60, hz)), maximum: Float(hz), preferred: Float(hz))
        // CAMetalDisplayLink would be the newer way, but it went silent for good after the screens were rearranged. Measured on macOS 27.2.
        guard let v else { return }
        let l = v.displayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = range
        link = l
        run {
            l.add(to: .current, forMode: .default)
        } alive: { [weak self] in
            self?.link === l
        }
        guard drawing == nil else { return }
        let t = Thread { [weak self] in self?.drawLoop { [weak self] in self != nil } }
        t.name = "draw"
        t.qualityOfService = .userInteractive
        t.threadPriority = 1
        drawing = t
        t.start()
    }
    private func run(_ begin: @escaping () -> Void, alive: @escaping () -> Bool) {
        let t = Thread {
            begin()
            while alive(), !Thread.current.isCancelled { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.5)) }
        }
        t.name = "beat"
        t.qualityOfService = .userInteractive
        t.threadPriority = 1
        thread = t
        t.start()
    }
    func stop() {
        link?.invalidate()
        link = nil
        thread?.cancel()
        thread = nil
    }
    /// On the display's beat: hand over the picture that is already finished, then ask for the next one.
    /// Drawing happens on another thread, so a slow frame, a busy graphics chip or a stuck app can never stop the beat.
    @objc private func tick(_ l: CADisplayLink) {
        let step = max(0.004, l.targetTimestamp - l.timestamp)
        let (ready, fresh) = state.withLockUnchecked { s -> (Int?, Bool) in
            let f = s.ready != nil && s.ready != s.onScreen
            if f { s.onScreen = s.ready } else if !s.resting { s.stats.repeated += 1 }
            s.next = (l.timestamp, step)
            return (s.ready, f)
        }
        if fresh, let i = ready {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            screen.contents = frames[i].surface
            CATransaction.commit()
            CATransaction.flush()
            if CACurrentMediaTime() - l.timestamp > 0.0025 { state.withLockUnchecked { $0.stats.slow += 1 } }
        }
        work.signal()
        beat()
    }
    /// Starts each picture halfway through a beat: late enough to use a fresh head position, early enough to be finished in time.
    /// How early depends on how long the slowest recent pictures took.
    private func drawLoop(_ alive: () -> Bool) {
        var slowest = 0.003
        while alive() {
            guard work.wait(timeout: .now() + 0.5) == .success else { continue }
            while work.wait(timeout: .now()) == .success {}
            let (tick, step) = state.withLockUnchecked { $0.next }, start = tick + step - min(step, slowest + 0.0015),
                now = CACurrentMediaTime()
            if start > now { mach_wait_until(mach_absolute_time() + Self.ticks(start - now)) }
            let target = tick + step * 2.04
            if !worthDrawing(target) {
                state.withLockUnchecked {
                    $0.resting = true
                    $0.total += 1
                    $0.stats.rested += 1
                    $0.lastDrawn = 0
                }
                continue
            }
            let (ready, on) = state.withLockUnchecked {
                $0.resting = false
                return ($0.ready, $0.onScreen)
            }
            guard
                let i = (1...frames.count).map({ (nextFrame + $0) % frames.count }).first(where: {
                    $0 != ready && $0 != on && !IOSurfaceIsInUse(frames[$0].surface)
                })
            else {
                state.withLockUnchecked { $0.stats.crowded += 1 }
                continue
            }
            nextFrame = i
            // It goes out on the next beat and is seen one beat after that (1.04 measured on the glasses with XREAL Home).
            let begin = CACurrentMediaTime()
            draw(frames[i].texture, target: target)
            slowest = max(CACurrentMediaTime() - begin, slowest * 0.998)
            state.withLockUnchecked { $0.ready = i }
        }
    }
    /// Reading is mostly holding still. When the new picture would look the same as the last one, not drawing it saves battery.
    /// A quarter of a pixel is the limit, so a slow turn still moves without steps, and the first real movement is drawn at once.
    private var last = (view: simd_double3x3?.none, changes: -1, frames: [Int](), pointer: CGPoint.zero, room: -1, at: 0.0)
    func worthDrawing(_ target: Double) -> Bool {
        let (s, changes, moving) = state.withLockUnchecked { ($0.setup, $0.changes, $0.settle || $0.setup.held != nil) },
            now = CACurrentMediaTime()
        let view = view(at: target + s.extraDelay, s), numbers = s.panes.map(\.capture.frame.number),
            pointer = CGEvent(source: nil)?.location ?? .zero, room = s.room?.version ?? 0
        let same: Bool = {
            guard let a = last.view, let b = view else { return false }
            let d = b * a.transpose
            return hypot(d[2].x, d[2].y) < 0.25 / 2028 && abs(d[0].y) < 0.25 / 1100
        }()
        // On a screen nobody can see, new pictures don't matter.
        let fresh =
            numbers.count != last.frames.count
            || zip(numbers, last.frames).enumerated().contains { i, n in n.0 != n.1 && inView(s.panes[i]) }
        if s.reading != .off || s.card != nil {
            if changes == last.changes, !moving, zip(numbers, last.frames).allSatisfy(==), numbers.count == last.frames.count,
                pointer == last.pointer, now - s.pulse > 0.8, now - last.at < 0.5
            {
                return false
            }
            last = (view, changes, numbers, pointer, room, now)
            return true
        }
        if same, !moving, !fresh, changes == last.changes, pointer == last.pointer, room == last.room, now - s.pulse > 0.8,
            now - last.at < 0.5
        {
            return false
        }
        last = (view, changes, numbers, pointer, room, now)
        return true
    }
    /// Could any of this screen be seen now, with a little to spare for a quick turn?
    func inView(_ p: Pane, spare: Double = 8, from v: simd_double3x3? = nil) -> Bool {
        let (l, a) = state.withLockUnchecked { ($0.look, ($0.swing, $0.lift)) }, g = HeadView.angles(v ?? l.m),
            z = Layout.span(p.size, p.place.distance)
        return abs(Place.wrap(p.place.yaw + a.0 - g.yaw)) < z.w / 2 + 26 + spare
            && abs(p.place.pitch + a.1 - g.pitch) < z.h / 2 + 16 + spare
    }
    private static let perSecond: Double = {
        var t = mach_timebase_info()
        mach_timebase_info(&t)
        return 1e9 * Double(t.denom) / Double(t.numer)
    }()
    private static func ticks(_ s: Double) -> UInt64 { UInt64(max(0, s) * perSecond) }
    private let work = DispatchSemaphore(value: 0)
    /// Keeps macOS showing every picture: without something presented each frame, it may show only every second one.
    /// It also tells us when pictures really appear. It has its own queue, so it can wait without holding anything up.
    private func beat() {
        guard
            state.withLockUnchecked({ s in
                if s.beating { return false }
                s.beating = true
                return true
            })
        else { return }
        side.async { [self] in
            autoreleasepool {
                defer { state.withLockUnchecked { $0.beating = false } }
                guard let d = layer.nextDrawable(), let b = queue.makeCommandBuffer() else { return }
                let p = MTLRenderPassDescriptor()
                p.colorAttachments[0].texture = d.texture
                p.colorAttachments[0].loadAction = .clear
                p.colorAttachments[0].storeAction = .store
                b.makeRenderCommandEncoder(descriptor: p)?.endEncoding()
                b.present(d)
                b.commit()
            }
        }
    }
    private func makeFrames(_ size: CGSize) {
        guard frames.first.map({ $0.texture.width != Int(size.width) || $0.texture.height != Int(size.height) }) ?? true else { return }
        frames = (0..<6).compactMap { _ in
            let w = Int(size.width), h = Int(size.height)
            guard let s = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA])
            else { return nil }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = .renderTarget
            d.storageMode = .shared
            IOSurfaceSetValue(s, kIOSurfaceColorSpace, CGColorSpace.sRGB)
            return device.makeTexture(descriptor: d, iosurface: s, plane: 0).map { (s, $0) }
        }
    }

    private struct Corner {
        var m: simd_float3x3, size: SIMD2<Float>, light: Float, glow: Float = 0, dark: Float = 0, sharp: Float = 0, square: Float = 0
    }
    private struct Wall { var toRoom: simd_float3x3, eye: SIMD3<Float>, half: SIMD2<Float>, distance: Float, light: Float, span: Float }
    /// Window points -> clip space, with the depth kept so text is not bent when a screen is seen at an angle.
    static func clip(_ m: simd_double3x3, _ s: CGSize) -> simd_float3x3 {
        let c = simd_double3x3(rows: [[2 / s.width, 0, -1], [0, 2 / s.height, -1], [0, 0, 1]]) * m
        return simd_float3x3(SIMD3<Float>(c[0]), SIMD3<Float>(c[1]), SIMD3<Float>(c[2]))
    }

    /// A plain picture of a painted room, for the test's pretend camera.
    func photograph(_ t: MTLTexture, into: MTLTexture, back: simd_double3x3, eye: SIMD3<Double>, half: SIMD2<Double>, light: Double) {
        guard let c = queue.makeCommandBuffer() else { return }
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].texture = into
        p.colorAttachments[0].loadAction = .clear
        p.colorAttachments[0].storeAction = .store
        guard let e = c.makeRenderCommandEncoder(descriptor: p) else { return }
        var b = Wall(
            toRoom: simd_float3x3(SIMD3<Float>(back[0]), SIMD3<Float>(back[1]), SIMD3<Float>(back[2])), eye: SIMD3<Float>(eye),
            half: SIMD2<Float>(half), distance: Float(Room.distance), light: Float(light), span: Float(Room.span * .pi / 180))
        e.setRenderPipelineState(wall)
        e.setFragmentBytes(&b, length: MemoryLayout<Wall>.stride, index: 0)
        e.setFragmentTexture(t, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
        c.commit()
        c.waitUntilCompleted()
    }
    func draw(_ into: MTLTexture, target: Double) {
        autoreleasepool {
            let begin = CACurrentMediaTime(), (s, was, drawn) = state.withLockUnchecked { ($0.setup, $0.look, $0.lastGlide) }
            guard let buffer = queue.makeCommandBuffer() else { return }
            let size = CGSize(width: into.width, height: into.height), lens = Lens(size: size, diagonal: s.diagonal)
            if s.reading != .off || s.card != nil {
                flat(buffer, into, s, size, begin, target)
                return
            }
            // Screens glide to a new place instead of jumping there.
            let ease = 1 - exp(-min(0.05, begin - drawn) * 9)
            let (swing, lift) = state.withLockUnchecked { q -> (Double, Double) in
                let a = Place.wrap(s.swing - q.swing), b = s.lift - q.lift
                q.lastGlide = begin
                if hypot(a, b) < 0.02 {
                    q.swing = s.swing
                    q.lift = s.lift
                    q.settle = false
                } else {
                    q.swing = Place.wrap(q.swing + a * ease)
                    q.lift += b * ease
                    q.settle = true
                }
                return (q.swing, q.lift)
            }
            // Fresh pictures first, so the head position below is as new as it can be.
            var pictures: [(Pane, MTLTexture)] = []
            if s.aim == nil {
                let now = view(at: target + s.extraDelay, s)
                for (i, var p) in s.panes.enumerated() where inView(p, from: now) || i == s.held || s.panes.count == 1 {
                    if let t = texture(p.capture) {
                        p.place.yaw = Place.wrap(p.place.yaw + swing)
                        p.place.pitch += lift
                        p.held = i == s.held
                        pictures.append((p, t))
                    }
                }
            }
            let pointer = CGEvent(source: nil)?.location
            let when = target + s.extraDelay
            let tracked = view(at: when, s)
            let look: Look
            if let tracked {
                look = Look(m: tracked, neck: true)
            } else {
                // No head tracking: glide to whichever screen the pointer is on, so the glasses are still useful.
                var a = HeadView.angles(was.m)
                if let q = pointer, let p = s.panes.first(where: { $0.bounds.contains(q) }) {
                    a.yaw += Place.wrap(p.place.yaw + swing - a.yaw) * 0.12
                    a.pitch += (p.place.pitch + lift - a.pitch) * 0.12
                }
                look = Look(m: HeadView.matrix(yaw: a.yaw, pitch: a.pitch))
            }
            if s.held != nil {  // a little lag, so small head movements don't make it wobble
                let g = HeadView.angles(look.m),
                    h = state.withLockUnchecked { q -> (yaw: Double, pitch: Double) in
                        var h = q.heldAt ?? g
                        let k = 1 - exp(-min(0.05, begin - drawn) * 14)
                        h.yaw = Place.wrap(h.yaw + Place.wrap(g.yaw - h.yaw) * k)
                        h.pitch += (g.pitch - h.pitch) * k
                        q.heldAt = h
                        return h
                    }
                if let i = pictures.firstIndex(where: \.0.held) {
                    pictures[i].0.place.yaw = h.yaw
                    pictures[i].0.place.pitch = h.pitch
                    pictures.append(pictures.remove(at: i))
                }  // drawn last, in front of the others
            } else {
                state.withLockUnchecked { $0.heldAt = nil }
            }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = into
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)  // black is see-through on the glasses
            guard let e = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            if s.aim == nil, tracked != nil, let room = s.room, room.visible, s.roomLight > 0.01 {  // the painted room, seen from where your eyes are now
                let back = look.m.transpose
                var b = Wall(
                    toRoom: simd_float3x3(SIMD3<Float>(back[0]), SIMD3<Float>(back[1]), SIMD3<Float>(back[2])), eye: SIMD3<Float>(look.eye),
                    half: SIMD2(Float(size.width / 2 / lens.focal), Float(size.height / 2 / lens.focal)), distance: Float(Room.distance),
                    light: Float(s.roomLight * s.brightness), span: Float(Room.span * .pi / 180))
                e.setRenderPipelineState(wall)
                e.setFragmentBytes(&b, length: MemoryLayout<Wall>.stride, index: 0)
                e.setFragmentTexture(room.texture, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                for (p, _) in pictures {
                    guard let m = lens.mapping(p.place, p.size, look: look) else { continue }
                    var c = Corner(m: Self.clip(m, size), size: SIMD2(Float(p.size.width), Float(p.size.height)), light: 0.55)
                    e.setRenderPipelineState(shade)
                    e.setVertexBytes(&c, length: MemoryLayout<Corner>.stride, index: 0)
                    e.setFragmentBytes(&c, length: MemoryLayout<Corner>.stride, index: 0)
                    e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
            for (p, t) in pictures {
                guard let m = lens.mapping(p.place, p.size, look: look) else { continue }
                var c = Corner(
                    m: Self.clip(m, size), size: SIMD2(Float(p.size.width), Float(p.size.height)), light: Float(s.brightness),
                    glow: p.held ? 1 : 0, dark: p.dark ? 1 : 0, sharp: Float(s.sharp))
                e.setRenderPipelineState(pane)
                e.setVertexBytes(&c, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentBytes(&c, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentTexture(t, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                guard let q = pointer, p.bounds.contains(q), let i = s.pointer.image else { continue }
                let k = p.size.width / p.bounds.width * s.pointerScale, one = p.size.width / p.bounds.width,
                    z = CGSize(width: s.pointer.size.width * k, height: s.pointer.size.height * k)
                let x = (q.x - p.bounds.minX) * one - s.pointer.hot.x * k,
                    y = p.size.height - (q.y - p.bounds.minY) * one + s.pointer.hot.y * k - z.height
                let since = begin - s.pulse
                if since >= 0, since < 0.8 {  // a ring closes in on the pointer, so your eye finds it
                    let half = 40 + 260 * pow(1 - since / 0.8, 2), cx = (q.x - p.bounds.minX) * one,
                        cy = p.size.height - (q.y - p.bounds.minY) * one
                    var o = Corner(
                        m: Self.clip(m * simd_double3x3(rows: [[1, 0, cx - half], [0, 1, cy - half], [0, 0, 1]]), size),
                        size: SIMD2(repeating: Float(half * 2)), light: Float(min(1, (0.8 - since) * 4)))
                    e.setRenderPipelineState(ring)
                    e.setVertexBytes(&o, length: MemoryLayout<Corner>.stride, index: 0)
                    e.setFragmentBytes(&o, length: MemoryLayout<Corner>.stride, index: 0)
                    e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
                var d = Corner(
                    m: Self.clip(m * simd_double3x3(rows: [[1, 0, x], [0, 1, y], [0, 0, 1]]), size),
                    size: SIMD2(Float(z.width), Float(z.height)), light: 1)
                e.setRenderPipelineState(sprite)
                e.setVertexBytes(&d, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentBytes(&d, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentTexture(i, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            if let i = s.aim {  // a cross fixed to the middle of the view
                var d = Corner(
                    m: Self.clip(simd_double3x3(rows: [[1, 0, size.width / 2 - 45], [0, 1, size.height / 2 - 45], [0, 0, 1]]), size),
                    size: SIMD2(90, 90), light: 1)
                e.setRenderPipelineState(sprite)
                e.setVertexBytes(&d, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentBytes(&d, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentTexture(i, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            if let n = s.note, s.aim == nil {  // a short message at the bottom of the view
                var d = Corner(
                    m: Self.clip(simd_double3x3(rows: [[1, 0, (size.width - n.size.width) / 2], [0, 1, 90], [0, 0, 1]]), size),
                    size: SIMD2(Float(n.size.width), Float(n.size.height)), light: 1)
                e.setRenderPipelineState(sprite)
                e.setVertexBytes(&d, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentBytes(&d, length: MemoryLayout<Corner>.stride, index: 0)
                e.setFragmentTexture(n.image, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            e.endEncoding()
            let hold = pictures.map(\.0.capture.frame.image)
            buffer.addCompletedHandler { [weak self] b in
                _ = hold
                let g = b.gpuEndTime - b.gpuStartTime
                self?.state.withLockUnchecked { $0.stats.gpu += g }
            }
            buffer.commit()
            buffer.waitUntilCompleted()
            let turn = acos(max(-1, min(1, simd_dot(was.m.transpose[2], look.m.transpose[2])))) * 180 / .pi
            let p = period
            state.withLockUnchecked {
                let gap = begin - $0.lastDrawn
                if $0.lastDrawn > 0, $0.stats.frames > 0 {
                    $0.stats.worst = max($0.stats.worst, gap)
                    if gap > p * 1.5 { $0.stats.missed += Int((gap / p).rounded()) - 1 }
                }
                $0.lastDrawn = begin
                $0.look = look
                $0.live = tracked != nil
                $0.total += 1
                $0.stats.frames += 1
                $0.stats.work += CACurrentMediaTime() - begin
                $0.stats.ahead += when - begin
                $0.stats.turned += turn
            }
        }
    }
    var period: Double {
        get { _period.withLock { $0 } }
        set { _period.withLock { $0 = newValue } }
    }
    private let _period = OSAllocatedUnfairLock(initialState: 1.0 / 60)

    /// Where the screen's bottom left corner goes, in glasses dots, so the pointer stays in view. Moves only when the pointer comes near an edge.
    static func corner(_ was: CGPoint, big: CGSize, view: CGSize, pointer q: CGPoint) -> CGPoint {  // q in dots from the screen's bottom left
        func one(_ o: Double, _ b: Double, _ v: Double, _ p: Double) -> Double {
            if b <= v { return ((v - b) / 2).rounded() }
            let edge = v * 0.12
            var o = o
            if p + o < edge { o = edge - p }
            if p + o > v - edge { o = v - edge - p }
            return min(0, max(v - b, o)).rounded()
        }
        return CGPoint(x: one(was.x, big.width, view.width, q.x), y: one(was.y, big.height, view.height, q.y))
    }
    /// Reading: no head movement, no angle, no resizing beyond what is needed.
    private func flat(_ buffer: MTLCommandBuffer, _ into: MTLTexture, _ s: Setup, _ size: CGSize, _ begin: Double, _ target: Double) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = into
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let e = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var hold: CVPixelBuffer?
        func put(
            _ p: MTLRenderPipelineState, _ t: MTLTexture, _ at: CGRect, light: Double = 1, dark: Bool = false, sharp: Double = 0,
            square: Bool = false
        ) {
            var c = Corner(
                m: Self.clip(simd_double3x3(rows: [[1, 0, at.minX], [0, 1, at.minY], [0, 0, 1]]), size),
                size: SIMD2(Float(at.width), Float(at.height)), light: Float(light), dark: dark ? 1 : 0, sharp: Float(sharp),
                square: square ? 1 : 0)
            e.setRenderPipelineState(p)
            e.setVertexBytes(&c, length: MemoryLayout<Corner>.stride, index: 0)
            e.setFragmentBytes(&c, length: MemoryLayout<Corner>.stride, index: 0)
            e.setFragmentTexture(t, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if let card = s.card {
            put(pane, card, CGRect(x: 0, y: 0, width: Double(card.width), height: Double(card.height)), square: true)
        } else {
            let q = CGEvent(source: nil)?.location ?? .zero, (was, at) = state.withLockUnchecked { ($0.reader, $0.corner) }
            if let p = s.panes.first(where: { $0.bounds.contains(q) }) ?? s.panes.first(where: { $0.capture.display == was })
                ?? s.panes.first, let t = texture(p.capture)
            {
                let k = s.reading == .close ? s.zoom : min(size.width / p.bounds.width, size.height / p.bounds.height),
                    big = CGSize(width: p.bounds.width * k, height: p.bounds.height * k), here = p.bounds.contains(q)
                let spot =
                    here
                    ? CGPoint(x: (q.x - p.bounds.minX) * k, y: big.height - (q.y - p.bounds.minY) * k)
                    : CGPoint(x: big.width / 2, y: big.height / 2)
                let o = Self.corner(
                    was == p.capture.display ? at : CGPoint(x: size.width / 2 - spot.x, y: size.height / 2 - spot.y), big: big, view: size,
                    pointer: spot)
                state.withLockUnchecked {
                    $0.reader = p.capture.display
                    $0.corner = o
                }
                hold = p.capture.frame.image
                put(pane, t, CGRect(origin: o, size: big), light: s.brightness, dark: p.dark, sharp: s.sharp, square: true)
                if here, let i = s.pointer.image {
                    let g = k * min(1.6, s.pointerScale), w = s.pointer.size.width * g, h = s.pointer.size.height * g
                    put(
                        sprite, i,
                        CGRect(x: o.x + spot.x - s.pointer.hot.x * g, y: o.y + spot.y + s.pointer.hot.y * g - h, width: w, height: h))
                }
            }
        }
        if let n = s.note {
            put(sprite, n.image, CGRect(x: ((size.width - n.size.width) / 2).rounded(), y: 90, width: n.size.width, height: n.size.height))
        }
        e.endEncoding()
        buffer.addCompletedHandler { [weak self] b in
            _ = hold
            let g = b.gpuEndTime - b.gpuStartTime
            self?.state.withLockUnchecked { $0.stats.gpu += g }
        }
        buffer.commit()
        buffer.waitUntilCompleted()
        let view = head(target)
        state.withLockUnchecked {
            $0.lastDrawn = 0
            $0.lastGlide = begin
            $0.swing = $0.setup.swing
            $0.lift = $0.setup.lift
            if let view { $0.look = Look(m: view, neck: true) }
            $0.live = view != nil
            $0.total += 1
            $0.stats.frames += 1
            $0.stats.work += CACurrentMediaTime() - begin
        }
    }
    private func texture(_ c: Capture) -> MTLTexture? {
        let f = c.frame, old = textures[c.display]
        if let old, old.number == f.number { return old.texture }
        guard let cache, let i = f.image else { return old?.texture }
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, i, nil, .bgra8Unorm, CVPixelBufferGetWidth(i), CVPixelBufferGetHeight(i), 0, &t)
        guard let t, let m = CVMetalTextureGetTexture(t) else { return old?.texture }
        textures[c.display] = (f.number, m, t)
        return m
    }

    static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Corner { float3x3 m; float2 size; float light, glow, dark, sharp, square; };
        struct Wall { float3x3 toRoom; float3 eye; float2 half_; float distance, light, span; };
        struct V { float4 at [[position]]; float2 uv; };
        vertex V corner(uint i [[vertex_id]], constant Corner& c [[buffer(0)]]) {
            float2 k = float2(i & 1, i >> 1), grow = 1.5 / c.size;      // a little bigger, so the edge has room to be smoothed
            k = k * (1 + 2 * grow) - grow;
            float3 p = c.m * float3(k * c.size, 1);
            V v; v.at = float4(p.xy, p.z * 0.5, p.z); v.uv = float2(k.x, 1 - k.y); return v;
        }
        static float edge(float2 uv) { float2 w = max(fwidth(uv), 1e-6), d = min(uv, 1 - uv) / w + 0.5; return saturate(min(d.x, d.y)); }
        constexpr sampler near_(filter::linear, address::clamp_to_edge);
        // The Mac picture has about twice as many pixels as the glasses can show. Four samples spread over each glasses pixel use all of them,
        // so letters keep their shape and don't shimmer when the head moves. A light sharpen puts back what averaging takes away.
        static float4 curve(float f) {      // Catmull-Rom weights for the four dots around a point
        return float4(((-0.5 * f + 1.0) * f - 0.5) * f, (1.5 * f - 2.5) * f * f + 1.0, ((-1.5 * f + 2.0) * f + 0.5) * f, (0.5 * f - 0.5) * f * f); }
        fragment float4 pane(V v [[stage_in]], texture2d<float> t [[texture(0)]], constant Corner& c [[buffer(0)]]) {
            float2 dx = dfdx(v.uv), dy = dfdy(v.uv), uv = v.uv, dots = float2(t.get_width(), t.get_height()); float many = max(length(dx * dots), length(dy * dots)); float3 r;
            if (many > 0.98 && many < 1.02) r = t.sample(near_, uv).rgb;       // dot for dot: leave macOS's own letters exactly as they are
            else {
                float3 a = 0;
                if (many < 1) {     // stretched: a curve through 16 dots keeps edges crisp where a straight line would blur them
                    float2 p = uv * dots - 0.5, o = floor(p), f = p - o; int2 end = int2(dots) - 1; float4 wx = curve(f.x), wy = curve(f.y);
                    for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) a += t.read(uint2(clamp(int2(o) + int2(x, y) - 1, int2(0), end))).rgb * wx[x] * wy[y];
                }
                else if (many < 1.7) a = (t.sample(near_, uv + dx * 0.125 + dy * 0.375).rgb + t.sample(near_, uv - dx * 0.125 - dy * 0.375).rgb + t.sample(near_, uv + dx * 0.375 - dy * 0.125).rgb + t.sample(near_, uv - dx * 0.375 + dy * 0.125).rgb) * 0.25;
                else {      // small screens squeeze many dots into one, so more of them have to be looked at or thin strokes flicker away
                    const float at[4] = { -0.75, -0.25, 0.25, 0.75 }, w[4] = { 0.1, 0.4, 0.4, 0.1 };
                    for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) a += t.sample(near_, uv + dx * at[x] + dy * at[y]).rgb * w[x] * w[y];
                }
                float3 b = (t.sample(near_, uv + dx).rgb + t.sample(near_, uv - dx).rgb + t.sample(near_, uv + dy).rgb + t.sample(near_, uv - dy).rgb) * 0.25;
                r = saturate(a + c.sharp * (many < 1 ? 0.2 : 1.0) * (a - b));
            }
            if (c.dark > 0.5) { float hi = max(r.r, max(r.g, r.b)), lo = min(r.r, min(r.g, r.b)); r = saturate(r + 1 - hi - lo); }      // light and dark change places, colours stay
            r *= c.light;
            // Slightly rounded corners, and a bright rim while the screen is being moved.
            float2 q = abs(uv - 0.5) * c.size - c.size * 0.5 + 14; float far = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - 14, w = max(fwidth(far), 1e-4);
            r = mix(r, float3(0.3, 0.75, 1.0), c.glow * smoothstep(-9.0, -6.0, far)); float e = c.square > 0.5 ? 1.0 : saturate(0.5 - far / w); return float4(r * e, e);
        }
        vertex V whole(uint i [[vertex_id]]) { float2 k = float2((i << 1) & 2, i & 2); V v; v.at = float4(k * 2 - 1, 0, 1); v.uv = k * 2 - 1; return v; }
        constexpr sampler round_(filter::linear, s_address::repeat, t_address::clamp_to_edge);
        fragment float4 wall(V v [[stage_in]], texture2d<float> t [[texture(0)]], constant Wall& b [[buffer(0)]]) {
            float3 d = normalize(b.toRoom * float3(v.uv * b.half_, 1)); float k = dot(b.eye, d);
            float3 x = (b.eye + d * (-k + sqrt(k * k - dot(b.eye, b.eye) + b.distance * b.distance))) / b.distance;
            float4 c = t.sample(round_, float2(atan2(x.x, x.z) / (2 * M_PI_F) + 0.5, 0.5 - asin(clamp(x.y, -1.0, 1.0)) / b.span), level(0));
            return float4(c.rgb / max(c.a, 0.02) * smoothstep(0.02, 0.5, c.a) * b.light, 1);
        }
        // A soft shadow on the wall behind each screen.
        vertex V around(uint i [[vertex_id]], constant Corner& c [[buffer(0)]]) {
            float2 k = float2(i & 1, i >> 1), grow = 130 / c.size; k = k * (1 + 2 * grow) - grow;
            float3 p = c.m * float3(k * c.size, 1); V v; v.at = float4(p.xy, p.z * 0.5, p.z); v.uv = (k - 0.5) * c.size; return v;
        }
        fragment float4 shade(V v [[stage_in]], constant Corner& c [[buffer(0)]]) {
            float2 q = abs(v.uv + float2(0, 14)) - c.size * 0.5; float far = length(max(q, 0.0)); return float4(0, 0, 0, c.light * exp(-far * far / 2400)); }
        fragment float4 ring(V v [[stage_in]], constant Corner& c [[buffer(0)]]) {
            float r = length(v.uv - 0.5) * c.size.x, far = abs(r - c.size.x * 0.5 + 12), a = saturate(5.5 - far) * c.light; return float4(float3(0.3, 0.75, 1.0) * a, a); }
        fragment float4 sprite(V v [[stage_in]], texture2d<float> t [[texture(0)]]) { return t.sample(near_, v.uv) * edge(v.uv); }
        """
}
