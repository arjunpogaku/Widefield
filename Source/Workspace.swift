import AppKit
import Carbon.HIToolbox
import Combine
import MetalKit

/// Starts and stops everything, and keeps it going when the glasses are unplugged or the Mac sleeps.
@MainActor final class Workspace: ObservableObject {
    enum Phase: Equatable { case off, starting, on, stopping }
    @Published private(set) var phase = Phase.off
    @Published var problem: String?
    @Published private(set) var glassesHere = false
    @Published private(set) var tracking = false
    @Published private(set) var blocked = false
    /// A VPN has taken over the way to the glasses.
    @Published private(set) var detour = false
    @Published private(set) var canSee = CGPreflightScreenCaptureAccess()
    @Published var choices: Choices {
        didSet {
            guard choices != oldValue else { return }
            if !testing, let d = try? JSONEncoder().encode(choices) { UserDefaults.standard.set(d, forKey: "choices") }
            changed(from: oldValue)
        }
    }

    private func changed(from o: Choices) {
        if choices.width != o.width, choices.spots == o.spots, !choices.spots.isEmpty {  // moved screens keep their arrangement when everything grows
            var moved = o
            moved.scale(to: choices.width)
            choices.spots = moved.spots
            if phase != .on { return }
        }
        if choices.dim != o.dim, phase == .on { choices.dim ? Laptop.dim() : Laptop.restore() }
        if choices.room != o.room { if phase == .on { startRoom() } }
        guard phase == .on else { return }
        if choices.arrangement != o.arrangement { Task { await change() } }
        if choices.screens == o.screens, choices.text == o.text, choices.tall == o.tall { place() }
    }
    static var glassesName = "xreal"
    @Published private(set) var aiming = false
    @Published private(set) var roomStage = Room.Stage.off
    @Published private(set) var holding = false
    @Published private(set) var reading = Renderer.Reading.off
    @Published private(set) var checking = false
    @Published private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private(set) var room: Room?
    let sensor: Head?, renderer: Renderer?
    private var motion: MotionLink? { sensor?.motion }
    private let screens = Screens(), testing: Bool
    private var captures: [Capture] = [], window: NSWindow?, timer: Timer?, shapeTimer: Timer?, awake: NSObjectProtocol?,
        stoppedByHand = false, reported = 0.0, cursorSeen = Data(), cursorSeed: Int32 = -1, gone: Double?, blinked = false,
        centring = false, still = 0,
        changing = false, watch: Watch?, noteTimer: Timer?, eyeOn = false, eyeWait: Task<Void, Never>?, eyeChanged = Date.distantPast,
        eyeSick = false, painting = 0, lastPointer = CGPoint.zero, pointerStill = 0, away = 0, moved = Set<CGDirectDisplayID>(),
        waking: [CGDirectDisplayID: Int] = [:]

    init(head: (@Sendable (Double) -> simd_double3x3?)? = nil) {
        testing = head != nil
        // Take over what XREAL Home already measured about these glasses.
        let home = UserDefaults(suiteName: "local.xreal-home"), own = UserDefaults.standard
        for k in ["gyroError"] where own.object(forKey: k) == nil { if let v = home?.object(forKey: k) { own.set(v, forKey: k) } }
        let saved = own.data(forKey: "choices").flatMap { try? JSONDecoder().decode(Choices.self, from: $0) } ?? Choices()
        let mine = saved.updated()
        if !testing, mine != saved, let d = try? JSONEncoder().encode(mine) { own.set(d, forKey: "choices") }
        choices = mine
        let m = head == nil ? Head() : nil
        sensor = m
        renderer = try? Renderer(head: head ?? { t in m?.view(at: t) })
        if let r = renderer, let m {
            var eye = own.data(forKey: "eye").flatMap { try? JSONDecoder().decode(Room.Eye.self, from: $0) }
            // XREAL Home may have measured this pair already, with a picture half as big again. The delay is different here, so it is still learned afresh.
            if eye == nil,
                let d = try? Data(
                    contentsOf: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(
                        path: "XREAL Home/calibration.json")), let a = try? JSONDecoder().decode([Double].self, from: d), a.count == 7
            {
                eye = .init(focal: a[0] * 1280 / 1920, stretch: a[6], turn: Array(a[1...4]))
            }
            if eye == nil {
                let q = Head.mount(m.tilt)
                eye = .init(turn: [q.imag.x, q.imag.y, q.imag.z, q.real])
            }
            room = try? Room(
                device: r.device, queue: r.queue, eye: eye!, past: { [weak m] t in m?.past(t) },
                travel: { [weak m] in m?.travel() ?? ([], []) })
            EyeLink.shared.decoder.onPicture = { [weak room] i, t in room?.add(i, at: t) }
            EyeLink.shared.onState = { [weak self] s in Task { @MainActor in self?.camera(s) } }
            EyeLink.shared.onNote = { Diary.note("camera link: \($0)") }
            EyeLink.tries = 1  // never ask again and again: that is what seems to upset the glasses
            Laptop.restore()
        }
        watchRoom()
        if !testing {
            hotkeys()
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main)
            { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
            watch = Watch()
            look()
        }
    }
    static var glasses: NSScreen? { NSScreen.screens.first { $0.localizedName.localizedCaseInsensitiveContains(glassesName) } }
    static func id(_ s: NSScreen) -> CGDirectDisplayID { s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0 }

    /// Every second: what is plugged in, and is all well?
    private func look() {
        let here = Self.glasses != nil, s = motion?.snapshot
        if !canSee, CGPreflightScreenCaptureAccess() { canSee = true }
        if tracking != (s?.live ?? false) {
            tracking.toggle()
            Diary.note("head tracking \(tracking ? "on" : "off")")
        }
        if lowPower != ProcessInfo.processInfo.isLowPowerModeEnabled {
            lowPower.toggle()
            Diary.note("Low Power Mode \(lowPower ? "on" : "off")")
        }
        if blocked != (s?.blocked ?? false) { blocked.toggle() }
        if detour != (s?.detour ?? false) {
            detour.toggle()
            Diary.note(detour ? "a VPN is taking the connection to the glasses" : "the connection to the glasses is free again")
            if detour, phase == .on {
                say("A VPN is in the way of head tracking. Turn it off, replug the glasses, then turn it on again", for: 10)
            }
        }
        if here != glassesHere {
            glassesHere = here
            if !here {
                gone = CACurrentMediaTime()
            } else {
                gone = nil
                eyeSick = false
                Task { await EyeLink.shared.forgive() }
            }
            Diary.note(
                "glasses \(here ? "plugged in\(ProcessInfo.processInfo.isLowPowerModeEnabled ? ", Low Power Mode is on" : "")" : "unplugged")"
            )
        }
        // Changing screens makes the glasses blink off for a moment. Only a real unplug lasts.
        // This runs more often than once a second while screens change, so it goes by the clock.
        if !here {
            blinked = true
            if gone == nil { gone = CACurrentMediaTime() }
        }
        let unplugged = !here && !changing && CACurrentMediaTime() - (gone ?? .infinity) > 3
        if unplugged { stoppedByHand = false }
        if unplugged, phase == .on { Task { await close(byHand: false) } }
        if phase == .on, !changing, here, let g = Self.glasses, let w = window, w.frame != g.frame || blinked, let r = renderer {
            show(on: g, r)
        }
        // A change asked for while the glasses were blinking.
        if phase == .on, !changing, here, screens.plan != plan { Task { await change() } }
        if phase == .off, here, choices.auto, !stoppedByHand, canSee, problem == nil { start() }
        // The camera never stays on for long just because nobody looked around.
        if phase == .on, choices.room == .still, eyeOn || testing, roomStage != .done {
            painting += 1
            if painting > 90 {
                painting = 0
                Diary.note("room only partly painted: \(roomStage)")
                if room?.visible == true {
                    room?.finish()
                } else {
                    eye(false)
                    say("Couldn't paint the room. Is head tracking on, and the Eye attached?", for: 8)
                }
            }
        } else {
            painting = 0
        }
        if phase == .on, CACurrentMediaTime() - reported >= 60 { report() }
    }
    private func report() {
        guard let r = renderer else { return }
        let s = r.takeStats(), n = Double(max(1, s.frames)), now = CACurrentMediaTime(), covered = max(1, now - reported)
        reported = now
        Diary.note(
            String(
                format:
                    "last %.0f s: %.0f pictures a second, %.0f%% resting, %d missed, %d repeated, %d late, longest gap %.0f ms, head turned %.0f°, looking %.0f ms ahead, drawing %.1f ms, capture %.0f ms behind, memory %.0f MB, restarted %d times",
                covered, n / covered, Double(s.rested) / max(1, n + Double(s.rested)) * 100, s.missed, s.repeated, s.slow, s.worst * 1000,
                s.turned,
                s.ahead / n * 1000, s.gpu / n * 1000, (captures.map(\.frame.lag).max() ?? 0) * 1000, Self.memory(), r.restarts))
    }
    static func memory() -> Double {
        var i = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &i) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        return Double(i.phys_footprint) / 1e6
    }

    func start() {
        problem = nil
        stoppedByHand = false
        Task { await open() }
    }
    func open() async {
        guard phase == .off else { return }
        guard let r = renderer else {
            problem = "The graphics couldn't start."
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            problem = "Allow Screen Recording for Widefield, then open the app again."
            return
        }
        guard let g = Self.glasses else {
            problem = "Plug in the glasses first."
            return
        }
        phase = .starting
        let id = Self.id(g)
        do {
            let plan = plan
            try await screens.open(plan, glasses: id)
            captures = screens.slots.map { Capture($0.id, size: plan.size($0.column).doubled) }
            try await withThrowingTaskGroup(of: Void.self) { t in
                for c in captures { t.addTask { try await c.start() } }
                try await t.waitForAll()
            }
            guard let s = NSScreen.screens.first(where: { Self.id($0) == id }) else { throw Problem("The glasses were unplugged.") }
            r.change {
                $0.swing = 0
                $0.lift = 0
                $0.held = nil
            }
            r.jump()
            holding = false
            waking = [:]
            place()
            show(on: s, r)
            awake = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated, .latencyCritical], reason: "Workspace in the glasses")
            phase = .on
            reported = CACurrentMediaTime()
            gone = nil
            centring = true
            still = 0
            _ = r.takeStats()
            if choices.dim, !testing { Laptop.dim() }
            CGWarpMouseCursorPosition(CGPoint(x: plan.size(0).width / 2, y: plan.size(0).height / 2))
            Diary.note(
                "started: \(captures.count) screens, glasses \(Int(s.frame.width))x\(Int(s.frame.height)) at \(s.maximumFramesPerSecond) Hz, head tracking \(tracking ? "on" : "off"), text \(Int(choices.text)), room \(choices.room.rawValue)"
            )
        } catch {
            await close(byHand: false)
            problem = error.localizedDescription
            Diary.note("couldn't start: \(error.localizedDescription)")
        }
    }
    func stop() { Task { await close(byHand: true) } }
    func close(byHand: Bool) async {
        if byHand { stoppedByHand = true }
        guard phase != .off else { return }
        if phase == .on {
            report()
            Diary.note("stopped")
        }
        phase = .stopping
        aiming = false
        reading = .off
        checking = false
        holding = false
        endRoom()
        if !testing { Laptop.restore() }
        shapeTimer?.invalidate()
        shapeTimer = nil
        renderer?.stop()
        renderer?.change {
            $0.reading = .off
            $0.card = nil
            $0.panes = []
            $0.aim = nil
            $0.held = nil
            $0.note = nil
            $0.room = nil
        }
        window?.orderOut(nil)
        window = nil
        let ending = captures
        captures = []
        for c in ending { await c.end() }
        await screens.close()
        if let a = awake { ProcessInfo.processInfo.endActivity(a) }
        awake = nil
        phase = .off
    }
    private var plan: Screens.Plan {
        let columns = Screens.columns(choices.screens)
        let spots = zip(columns, spots).map { c, s in (column: c, spot: s, span: Self.span(choices.width * s.scale, tall: isTall(c))) }
        return .init(
            columns: columns, points: CGSize(width: choices.text, height: choices.text * 9 / 16),
            tall: Set(choices.tall).intersection(columns),
            cells: Screens.cells(spots), dark: choices.dim && !testing)
    }
    private func isTall(_ column: Int) -> Bool { choices.tall.contains(column) }
    /// Another number of screens, another text size or another arrangement, without starting over: the glasses keep drawing.
    private func change() async {
        guard !changing, let g = Self.glasses else { return }
        changing = true
        defer {
            changing = false
            gone = nil
        }
        do {
            var done: Choices?
            while phase == .on, done?.arrangement != choices.arrangement {
                // Several changes in a row, like text size and then the number of screens, become one.
                repeat {
                    done = choices
                    try await Task.sleep(for: .milliseconds(testing ? 50 : 400))
                } while done?.arrangement != choices.arrangement
                guard phase == .on, let c = done else { break }
                let began = CACurrentMediaTime(), next = plan, before = screens.plan
                let fresh = next.columns.count > screens.slots.count
                let leaving = Set(
                    screens.slots.filter {
                        fresh || !next.columns.contains($0.column) || next.size($0.column) != before.size($0.column)
                    }.map(\.id))
                if fresh { say("One moment…", for: 20) }
                for c in captures where leaving.contains(c.display) { await c.end() }
                captures.removeAll { leaving.contains($0.display) }
                try await screens.open(next, glasses: Self.id(g))
                let arranged = CACurrentMediaTime()
                var all: [Capture] = []
                for s in screens.slots {
                    if let c = captures.first(where: { $0.display == s.id }) {
                        all.append(c)
                    } else {
                        let c = Capture(s.id, size: next.size(s.column).doubled)
                        try await c.start()
                        all.append(c)
                    }
                }
                guard phase == .on else {  // stopped in the meantime
                    all.forEach { $0.stop() }
                    return
                }
                Diary.note(
                    String(
                        format: "now %d screens, text %.0f, %d upright. The Mac took %.1f s, the pictures %.1f s", all.count, c.text,
                        next.tall.count, arranged - began, CACurrentMediaTime() - arranged))
                captures = all
                place()
                if fresh { say(nil) }
            }
        } catch {
            guard phase == .on else { return }  // stopped in the meantime, so of course screens went missing
            await close(byHand: false)
            problem = error.localizedDescription
            Diary.note("couldn't change screens: \(error.localizedDescription)")
        }
    }

    private func show(on s: NSScreen, _ r: Renderer) {
        // Moved, but still the same size: take the window along. A new one would hold the picture still for a moment.
        if let w = window, w.frame.size == s.frame.size, !blinked {
            w.setFrame(s.frame, display: false)
            return
        }
        blinked = false
        window?.orderOut(nil)
        shapeTimer?.invalidate()
        let w = NSWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.ignoresMouseEvents = true
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        let v = NSView(frame: CGRect(origin: .zero, size: s.frame.size))
        r.attach(to: v)
        w.contentView = v
        w.setFrame(s.frame, display: true)
        w.orderFrontRegardless()
        window = w
        let m = CGDisplayCopyDisplayMode(Self.id(s)), hz = max(30, s.maximumFramesPerSecond)
        r.period = 1 / Double(hz)
        r.start(size: CGSize(width: m?.pixelWidth ?? Int(s.frame.width), height: m?.pixelHeight ?? Int(s.frame.height)), hz: hz, view: v)
        shape()
        shapeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.shape()
                self?.settle()
                self?.follow()
                self?.renderer?.keepAlive()
            }
        }
    }
    /// Side by side on a curve, all facing you, unless you have moved them.
    static func usual(_ n: Int, width: Double, tall: Set<Int> = []) -> [Spot] {
        let columns = Screens.columns(n), main = span(width, tall: tall.contains(0)).width
        return columns.map { c in Spot(yaw: Double(c) * ((main + span(width, tall: tall.contains(c)).width) / 2 + gap)) }
    }
    static let gap = 1.5
    private var spots: [Spot] {
        choices.spots["\(choices.screens)"].flatMap { $0.count == choices.screens ? $0 : nil }
            ?? Self.usual(choices.screens, width: choices.width, tall: Set(choices.tall))
    }
    /// `width` is how wide a screen lying down looks, in degrees. An upright one is the same screen turned, so its letters are the same size.
    static func size(_ width: Double, tall: Bool = false) -> CGSize {
        let long = 2 * Lens.pointsPerMetre * 2 * tan(min(110, width) * .pi / 360), short = long * 9 / 16
        return tall ? CGSize(width: short, height: long) : CGSize(width: long, height: short)
    }
    static func span(_ width: Double, tall: Bool) -> CGSize {
        let s = Layout.span(size(width, tall: tall), 2)
        return CGSize(width: s.w, height: s.h)
    }
    private func place() {
        // While screens are being added or removed, the ones that are there keep their places.
        let all = Array(zip(Screens.columns(choices.screens), spots)), c = choices
        let p = captures.enumerated().compactMap { i, k -> Renderer.Pane? in
            let col = screens.slots.first { $0.id == k.display }?.column ?? 0,
                s = all.first { $0.0 == col }?.1 ?? Spot(yaw: Double(col) * (c.width + Self.gap))
            return .init(
                capture: k, bounds: CGDisplayBounds(k.display), place: Place(yaw: s.yaw, pitch: s.pitch, distance: 2),
                size: Self.size(c.width * s.scale, tall: isTall(col)), dark: c.dark.contains(col))
        }
        renderer?.change {
            $0.panes = p
            $0.diagonal = c.diagonal
            $0.extraDelay = c.extraDelay
            $0.brightness = c.brightness
            $0.roomLight = c.roomLight
            $0.pointerScale = c.pointer
            $0.sharp = c.sharp
            $0.zoom = c.zoom
            $0.steady = c.steady ? Steady.slack : 0
        }
    }

    // MARK: Moving screens

    /// Pick up the screen you're looking at, look where you want it, and put it down.
    func grab() {
        guard phase == .on, !aiming, reading == .off, let r = renderer else { return }
        if holding {
            drop()
            return
        }
        guard let i = lookedAt(reach: 6) else {
            NSSound.beep()
            return
        }
        holding = true
        r.change { $0.held = i }
        say("Look where you want it.  ⌃⌥G puts it down,  ⌃⌥= and ⌃⌥− change its size", for: 0)
    }
    private func drop() {
        guard let r = renderer, let i = r.setup.held, let at = r.heldAt,
            let slot = screens.slots.firstIndex(where: { $0.id == r.setup.panes[safe: i]?.capture.display })
        else {
            holding = false
            renderer?.change { $0.held = nil }
            say(nil)
            return
        }
        let on = r.shown
        var s = spots
        s[slot].yaw = Place.wrap(at.yaw - on.swing)
        s[slot].pitch = at.pitch - on.lift
        s = Self.tidy(s, moved: slot, width: choices.width, tall: Screens.columns(choices.screens).map(isTall))
        // The main screen stays the middle of everything, so recentring keeps meaning the same thing.
        let main = Screens.columns(choices.screens).firstIndex(of: 0) ?? 0, m = s[main]
        for k in s.indices {
            s[k].yaw = Place.wrap(s[k].yaw - m.yaw)
            s[k].pitch -= m.pitch
        }
        r.change {
            $0.held = nil
            $0.swing = Place.wrap(on.swing + m.yaw)
            $0.lift = on.lift + m.pitch
            for k in $0.panes.indices {
                if let n = screens.slots.firstIndex(where: { [p = $0.panes[k]] in $0.id == p.capture.display }) {
                    $0.panes[k].place.yaw = s[n].yaw
                    $0.panes[k].place.pitch = s[n].pitch
                }
            }
        }
        r.jump()
        holding = false
        say(nil)
        choices.spots["\(choices.screens)"] = s
        Diary.note(String(format: "screen moved to %.0f°, %.0f°", s[slot].yaw, s[slot].pitch))
    }
    /// Lines a screen up with its neighbours when it's nearly there, and never leaves it on top of another.
    static func tidy(_ all: [Spot], moved i: Int, width: Double, tall: [Bool] = []) -> [Spot] {
        var o = all
        func place(_ k: Int) -> (Place, CGSize) {
            (Place(yaw: all[k].yaw, pitch: all[k].pitch, distance: 2), size(width * all[k].scale, tall: tall[safe: k] ?? false))
        }
        let me = place(i), others = all.indices.filter { $0 != i }.map { place($0) }
        var p = Layout.snap(me.0, me.1, others: others, reach: 3, gap: 1.5)
        // Nearly above or below another one: line up the middles, and close the gap.
        for q in others {
            let a = Layout.span(me.1, 2), b = Layout.span(q.1, 2), dx = Place.wrap(p.yaw - q.0.yaw), dy = p.pitch - q.0.pitch,
                high = (a.h + b.h) / 2 + 1.5
            if abs(dx) < 7, abs(dy) > high * 0.6, abs(abs(dy) - high) < 8 {
                p.yaw = q.0.yaw
                p.pitch = q.0.pitch + (dy < 0 ? -high : high)
            }
        }
        for _ in 0..<4 {
            guard let q = others.first(where: { Layout.overlaps(p, me.1, $0.0, $0.1, gap: 0.5) }) else { break }
            let a = Layout.span(me.1, 2), b = Layout.span(q.1, 2), dx = Place.wrap(p.yaw - q.0.yaw), dy = p.pitch - q.0.pitch,
                wx = (a.w + b.w) / 2 + 1.5, wy = (a.h + b.h) / 2 + 1.5
            if wx - abs(dx) < wy - abs(dy) {
                p.yaw = Place.wrap(q.0.yaw + (dx < 0 ? -wx : wx))
            } else {
                p.pitch = q.0.pitch + (dy < 0 ? -wy : wy)
            }
        }
        o[i].yaw = p.yaw
        o[i].pitch = max(-60, min(60, p.pitch))
        return o
    }
    func tidyUp() { choices.spots["\(choices.screens)"] = nil }
    var arranged: Bool { choices.spots["\(choices.screens)"] != nil }
    // MARK: Reading

    /// A close, still view of the screen you're looking at, then all of it, then back to the room.
    func read() {
        guard phase == .on, !holding, !aiming, let r = renderer else { return }
        if checking {
            check()
            return
        }
        if reading == .off,
            let i = lookedAt(reach: 8) ?? gaze.flatMap({ nearest(r.setup.panes, swing: r.shown.swing, lift: r.shown.lift, $0) }),
            let q = CGEvent(source: nil)?.location, !r.setup.panes[i].bounds.contains(q)
        {
            fetch(r.setup.panes[i])
        }
        reading = reading == .off ? .close : reading == .close ? .whole : .off
        let k = reading
        r.change { $0.reading = k }
        say(
            k == .close
                ? "Reading.  ⌃⌥= and ⌃⌥− change the size,  ⌃⌥F shows the whole screen" : k == .whole ? "Whole screen.  ⌃⌥F goes back" : nil,
            for: 3)
        Diary.note("reading: \(k), \(choices.zoom) dots a point")
    }
    /// Swaps light and dark on the screen you're looking at. White pages glow in the glasses and eat into thin letters.
    func flip() {
        guard phase == .on, let r = renderer else { return }
        let q = CGEvent(source: nil)?.location ?? .zero
        guard let i = reading != .off ? r.setup.panes.firstIndex(where: { $0.bounds.contains(q) }) : lookedAt(reach: 6),
            let c = screens.slots.first(where: { $0.id == r.setup.panes[i].capture.display })?.column
        else {
            NSSound.beep()
            return
        }
        if let k = choices.dark.firstIndex(of: c) { choices.dark.remove(at: k) } else { choices.dark.append(c) }
    }
    func check() {
        guard phase == .on, let r = renderer else { return }
        checking.toggle()
        let t = checking ? Card.make(r, r.full) : nil
        r.change { $0.card = t }
        Diary.note("clarity check \(checking ? "shown" : "hidden")")
    }

    /// Turns the screen you're looking at upright, like a page, or back.
    func stand() {
        guard phase == .on, !holding, !changing, let r = renderer else { return }
        let q = CGEvent(source: nil)?.location ?? .zero
        guard let i = reading != .off ? r.setup.panes.firstIndex(where: { $0.bounds.contains(q) }) : lookedAt(reach: 6),
            let c = screens.slots.first(where: { $0.id == r.setup.panes[i].capture.display })?.column
        else {
            NSSound.beep()
            return
        }
        stand(c, !isTall(c))
    }
    func stand(_ column: Int, _ up: Bool) {
        guard up != isTall(column) else { return }
        var c = choices
        if up { c.tall.append(column) } else { c.tall.removeAll { $0 == column } }
        // Screens you moved stay where you put them, unless the turned one now covers another.
        let columns = Screens.columns(c.screens)
        if let moved = c.spots["\(c.screens)"], let i = columns.firstIndex(of: column) {
            var s = Self.tidy(moved, moved: i, width: c.width, tall: columns.map { c.tall.contains($0) })
            let main = s[columns.firstIndex(of: 0) ?? 0]
            for k in s.indices {
                s[k].yaw = Place.wrap(s[k].yaw - main.yaw)
                s[k].pitch -= main.pitch
            }
            c.spots["\(c.screens)"] = s
        }
        choices = c
    }
    func isUpright(_ column: Int) -> Bool { isTall(column) }

    /// Brings the first, second or third screen from the left straight to you.
    func bring(_ n: Int) {
        guard phase == .on, !holding, let r = renderer else { return }
        let row = r.setup.panes.sorted { ($0.place.yaw, $0.place.pitch) < ($1.place.yaw, $1.place.pitch) }
        guard let p = row[safe: n - 1] else {
            NSSound.beep()
            return
        }
        if reading != .off { fetch(p) } else { face(p) }
    }

    /// Brings the next screen round to where you're already facing, so your neck doesn't have to do it.
    func turn(_ way: Double) {
        if reading != .off, phase == .on, let r = renderer, let q = CGEvent(source: nil)?.location {
            let row = r.setup.panes.sorted { ($0.place.yaw, $0.place.pitch) < ($1.place.yaw, $1.place.pitch) },
                k = row.firstIndex { $0.bounds.contains(q) } ?? 0
            fetch(row[max(0, min(row.count - 1, k + (way > 0 ? 1 : -1)))])
            return
        }
        guard phase == .on, !holding, let r = renderer, let g = gaze else { return }
        let p = r.setup.panes, on = r.setup.swing
        guard let i = nearest(p, swing: on, lift: r.setup.lift, g) else { return }
        let row = p.sorted { ($0.place.yaw, $0.place.pitch) < ($1.place.yaw, $1.place.pitch) },
            k = row.firstIndex { $0.capture === p[i].capture }!, next = row[max(0, min(row.count - 1, k + (way > 0 ? 1 : -1)))]
        face(next)
    }
    /// Turns the whole arrangement so this screen is where you're looking, and takes the pointer there.
    private func face(_ p: Renderer.Pane) {
        guard let r = renderer, let g = gaze else { return }
        r.change {
            $0.swing = Place.wrap(g.yaw - p.place.yaw)
            $0.lift = max(-45, min(45, g.pitch)) - p.place.pitch
        }
        centring = false
        let middle = CGPoint(x: p.bounds.midX, y: p.bounds.midY)
        CGWarpMouseCursorPosition(middle)
        CGAssociateMouseAndMouseCursorPosition(1)
        lastPointer = middle
    }
    private var gaze: (yaw: Double, pitch: Double)? { renderer.flatMap { $0.live ? HeadView.angles($0.look.m) : nil } }
    private func nearest(_ p: [Renderer.Pane], swing: Double, lift: Double, _ g: (yaw: Double, pitch: Double)) -> Int? {
        p.indices.min { Self.off(p[$0], g, swing, lift) < Self.off(p[$1], g, swing, lift) }
    }
    /// The screen your head points at, if it points at one.
    private func lookedAt(reach: Double) -> Int? {
        guard let r = renderer, let g = gaze else { return nil }
        let p = r.setup.panes, on = r.shown
        return p.indices.filter {
            let z = Layout.span(p[$0].size, 2)
            return abs(Place.wrap(p[$0].place.yaw + on.swing - g.yaw)) < z.w / 2 + reach
                && abs(p[$0].place.pitch + on.lift - g.pitch) < z.h / 2 + reach
        }.min { Self.off(p[$0], g, on.swing, on.lift) < Self.off(p[$1], g, on.swing, on.lift) }
    }
    /// Twenty times a second: the pointer, the screens you can't see, and your chair.
    private func follow() {
        guard phase == .on, !changing, let r = renderer else { return }
        let q = CGEvent(source: nil)?.location ?? .zero, p = r.setup.panes, far = hypot(q.x - lastPointer.x, q.y - lastPointer.y)
        // You start moving the mouse after a pause, and the pointer is on a screen you aren't looking at: it comes to you.
        if far > 3 {
            if choices.bring, !holding, reading == .off, pointerStill > 16, NSEvent.pressedMouseButtons == 0, let i = lookedAt(reach: -2),
                !p[i].bounds.contains(q)
            {
                fetch(p[i])
            } else {
                lastPointer = q
            }
            pointerStill = 0
        } else {
            pointerStill += 1
        }
        for x in p {
            let here = reading != .off ? x.bounds.contains(q) : r.inView(x, spare: 14)
            waking[x.capture.display] = here ? 0 : (waking[x.capture.display] ?? 0) + 1
            x.capture.slow((waking[x.capture.display] ?? 0) > 40)
        }
        // Turned the chair: after a moment the screens come round too.
        if choices.chair, !holding, reading == .off, let g = gaze {
            let on = r.setup
            let lost = !p.contains {
                let z = Layout.span($0.size, 2)
                return abs(Place.wrap($0.place.yaw + on.swing - g.yaw)) < z.w / 2 + 18
            }
            away = lost && (sensor?.settled ?? true) ? away + 1 : 0
            if away > 30 {
                away = 0
                r.change { $0.swing = g.yaw }
                Diary.note("screens followed the chair")
            }
        }
    }
    private func fetch(_ p: Renderer.Pane) {
        let c = CGPoint(x: p.bounds.midX, y: p.bounds.midY)
        CGWarpMouseCursorPosition(c)
        CGAssociateMouseAndMouseCursorPosition(1)
        lastPointer = c
        pointerStill = 0
        renderer?.change { $0.pulse = CACurrentMediaTime() }
    }

    // MARK: The room

    func say(_ text: String?, for seconds: Double = 4) {
        guard let r = renderer else { return }
        noteTimer?.invalidate()
        let n = text.flatMap { Sign.make($0, r) }
        r.change { $0.note = n }
        if text != nil, seconds > 0 {
            noteTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.renderer?.change { $0.note = nil } }
            }
        }
    }
    private func watchRoom() {
        room?.onStage = { [weak self] s in Task { @MainActor in self?.roomChanged(s) } }
        room?.onLearned = { [weak self] e in
            Task { @MainActor in
                guard self?.testing == false, let d = try? JSONEncoder().encode(e) else { return }
                UserDefaults.standard.set(d, forKey: "eye")
            }
        }
    }
    /// Lets the test use a pretend camera.
    func use(_ r: Room) {
        room = r
        watchRoom()
    }
    func startRoom(fresh: Bool = false) {
        guard phase == .on, let r = renderer, let room else { return }
        let mode = choices.room
        guard mode != .off else {
            endRoom()
            return
        }
        // Same place, same head tracking: the painting is still right, so the camera can stay off.
        if !fresh, mode == .still, room.stillGood {
            r.change { $0.room = room }
            roomStage = .done
            Diary.note("kept the painted room")
            return
        }
        if eyeSick, !testing {
            say("The camera needs a rest. Unplug the glasses and plug them back in to paint the room.", for: 6)
            return
        }
        room.begin(mode, tilt: sensor?.tilt ?? -37.5, front: r.setup.swing)
        r.change { $0.room = room }
        eye(true)
        say(
            Date().timeIntervalSince(eyeChanged) < 20 && !testing
                ? "The camera starts in a moment…" : "Look around slowly: left, right, up and down")
    }
    private func endRoom() {
        if room?.stage != .done { room?.begin(.off, tilt: -37.5, front: 0) }
        renderer?.change {
            $0.room = nil
            $0.note = nil
        }
        eye(false)
    }
    /// The camera is switched as rarely as possible. Many quick switches came just before the glasses stopped answering or restarted.
    private func eye(_ on: Bool) {
        guard !testing, on != eyeOn else { return }
        eyeOn = on
        eyeWait?.cancel()
        guard on else {
            if eyeLive {
                eyeLive = false
                eyeChanged = Date()
                Diary.note("camera no longer needed")
                Task { await EyeLink.shared.want(.view, false) }
            }
            return
        }
        let rest = max(1.5, 20 - Date().timeIntervalSince(eyeChanged))
        eyeWait = Task {
            try? await Task.sleep(for: .seconds(rest))
            guard !Task.isCancelled, eyeOn, phase == .on else { return }
            eyeLive = true
            Diary.note("camera wanted")
            await EyeLink.shared.forgive()
            await EyeLink.shared.want(.view, true)
        }
    }
    private var eyeLive = false
    func repaint() { startRoom(fresh: true) }
    func toggleRoom() { choices.room = choices.room == .off ? .still : .off }
    private func camera(_ s: EyeLink.State) {
        if s == .live {
            Diary.note("camera on")
            EyeLink.offFirst = false
        }
        if case .failed(let m) = s {
            let t = m.contains("iOS") ? "macOS is blocking the camera link. Allow Local Network for this app in System Settings." : m
            Diary.note("camera: \(t)")
            eyeSick = !m.contains("reach")
            room?.fail(t)
            eye(false)
        }
    }
    private func roomChanged(_ s: Room.Stage) {
        guard phase == .on, choices.room != .off || s == .off else { return }
        let was = roomStage
        roomStage = s
        switch s {
        case .looking(let d):
            if !holding {
                say(
                    room?.eye.learned == false
                        ? "Learning your camera: keep looking around slowly" : "Look around slowly   \(Int(d * 100))%", for: 6)
            }
        case .done:
            eye(false)
            if was != .done {
                say("Your room is ready")
                Diary.note("room painted, camera off")
            }
        case .live: if was != .live { say(nil) }
        case .failed(let m): say(m, for: 8)
        default: break
        }
    }
    /// Everything back to normal before the app goes away.
    func leave() async {
        await close(byHand: true)
        guard !testing else { return }
        let end = Date().addingTimeInterval(4)
        while Date() < end {
            let s = await EyeLink.shared.state
            guard s == .live || s == .starting else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The pointer's current shape (arrow, hand, text bar), so the drawn one matches.
    private func shape() {
        if let f = Self.seed {
            let n = f()
            guard n != cursorSeed else { return }
            cursorSeed = n
        }  // only when the pointer has really changed
        guard let r = renderer, let c = NSCursor.currentSystem else { return }
        var box = CGRect(origin: .zero, size: c.image.size)
        guard let i = c.image.cgImage(forProposedRect: &box, context: nil, hints: [.ctm: AffineTransform(scale: 2)]) else { return }
        let w = i.width, h = i.height
        guard w > 0, h > 0, w <= 512, h <= 512 else { return }
        var d = Data(count: w * h * 4)
        d.withUnsafeMutableBytes { b in
            CGContext(
                data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.draw(
                    i, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        guard d != cursorSeen else { return }
        cursorSeen = d
        let t = r.device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false))
        d.withUnsafeBytes {
            t?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4)
        }
        let p = Renderer.Pointer(image: t, size: c.image.size, hot: c.hotSpot)
        r.change { $0.pointer = p }
    }

    private static let seed = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCurrentCursorSeed").map {
        unsafeBitCast($0, to: (@convention(c) () -> Int32).self)
    }

    // MARK: Keys that work in every app

    func recentre() {
        if aiming {
            finishAiming()
            return
        }
        guard let g = sensor?.gaze(), let r = renderer else { return }
        let up = max(-45, min(45, g.pitch))
        r.change {
            $0.swing = g.yaw
            $0.lift = up
        }
        if centring { r.jump() }
        let first = centring
        centring = false
        if first, choices.room != .off { startRoom() }
        Diary.note(String(format: "recentred, looking %.0f° %@", abs(g.pitch), g.pitch < 0 ? "down" : "up"))
    }
    /// After starting, waits until the glasses are on your head and you have looked at one spot for a second.
    private func settle() {
        guard centring, !aiming, let h = sensor else { return }
        still = h.settled ? still + 1 : 0
        if still > 20 { recentre() }
    }
    /// The mirror check: a cross appears, you put it on your own eyes in a mirror and press the recentre key.
    func aim() {
        guard phase == .on, let r = renderer else { return }
        aiming = true
        let n = 180
        var d = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n where (abs(x - n / 2) < 3 || abs(y - n / 2) < 3) && hypot(Double(x - n / 2), Double(y - n / 2)) > 14 {
                let i = (y * n + x) * 4
                d[i + 1] = 255
                d[i + 3] = 255
            }
        }
        let t = r.device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm, width: n, height: n, mipmapped: false))
        t?.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: d, bytesPerRow: n * 4)
        r.change { $0.aim = t }
    }
    private func finishAiming() {
        guard let t = sensor?.setLevel() else {
            NSSound.beep()
            return
        }
        aiming = false
        renderer?.change { $0.aim = nil }
        Diary.note(String(format: "sensor angle measured: %.1f°", t))
        recentre()
        if choices.room != .off { startRoom(fresh: true) }
    }
    func resize(_ by: Double) {
        if reading != .off {
            if reading == .whole {
                reading = .close
                renderer?.change { $0.reading = .close }
            }
            choices.zoom = choices.zoom(by > 0 ? 1 : -1)
            return
        }
        if holding, let r = renderer, let i = r.setup.held,
            let n = screens.slots.firstIndex(where: { $0.id == r.setup.panes[safe: i]?.capture.display })
        {  // only the one you're holding
            var s = spots
            s[n].scale = min(2, max(0.5, s[n].scale + by / 40))
            choices.spots["\(choices.screens)"] = s
            return
        }
        choices.width = min(60, max(28, choices.width + by))
    }
    /// Brings the pointer to the screen you're looking at.
    func fetchPointer() {
        guard phase == .on, let r = renderer, let g = gaze else { return }
        let p = r.setup.panes, on = r.shown
        if let i = nearest(p, swing: on.swing, lift: on.lift, g) { fetch(p[i]) }
    }
    static func off(_ p: Renderer.Pane, _ g: (yaw: Double, pitch: Double), _ swing: Double, _ lift: Double) -> Double {
        hypot(Place.wrap(p.place.yaw + swing - g.yaw), p.place.pitch + lift - g.pitch)
    }

    private static var shared: Workspace?
    private func hotkeys() {
        Self.shared = self
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, e, _ in
                var id = EventHotKeyID()
                GetEventParameter(
                    e, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                    nil, &id)
                let n = id.id
                Task { @MainActor in
                    guard let w = Workspace.shared else { return }
                    switch n {
                    case 1: w.recentre()
                    case 2: if w.phase == .off { w.start() } else if w.phase == .on { w.stop() }
                    case 3: w.resize(2)
                    case 4: w.resize(-2)
                    case 5: w.fetchPointer()
                    case 6: w.grab()
                    case 7: w.turn(-1)
                    case 8: w.turn(1)
                    case 9: w.toggleRoom()
                    case 10: w.read()
                    case 11: w.flip()
                    case 12: w.stand()
                    case 13...15: w.bring(Int(n) - 12)
                    default: break
                    }
                }
                return noErr
            }, 1, &kind, nil, nil)
        let k = UInt32(controlKey | optionKey)
        for (n, key) in [
            (1, kVK_ANSI_R), (2, kVK_ANSI_W), (3, kVK_ANSI_Equal), (4, kVK_ANSI_Minus), (5, kVK_ANSI_P), (6, kVK_ANSI_G),
            (7, kVK_LeftArrow), (8, kVK_RightArrow), (9, kVK_ANSI_B), (10, kVK_ANSI_F), (11, kVK_ANSI_D),
            (12, kVK_ANSI_O), (13, kVK_ANSI_1), (14, kVK_ANSI_2), (15, kVK_ANSI_3),
        ] {
            var ref: EventHotKeyRef?
            let r = RegisterEventHotKey(
                UInt32(key), k, EventHotKeyID(signature: 0x58574B53, id: UInt32(n)), GetApplicationEventTarget(), 0, &ref)
            if r != noErr { Diary.note("shortcut \(n) is taken by another app") }
        }
    }
}
extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }
extension CGSize {
    /// Points to dots on a sharp screen.
    var doubled: CGSize { CGSize(width: width * 2, height: height * 2) }
}
