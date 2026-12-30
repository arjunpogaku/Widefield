import AppKit
import IOKit
import ScreenCaptureKit
import SwiftUI
import os

/// Runs the whole workspace against a pretend pair of glasses (a fourth extra screen) and a pretend head.
@MainActor enum WorkspaceTest {
    /// Someone sitting and reading: slow drifting, a small tremor, and a glance along the lines.
    nonisolated static func sway(_ t: Double) -> simd_double3x3 {
        HeadView.matrix(
            yaw: 0.5 * sin(t * 0.7) + 0.2 * sin(t * 1.9) + 0.006 * sin(t * 50),
            pitch: 0.3 * sin(t * 0.5) + 0.12 * sin(t * 1.6) + 0.006 * cos(t * 47))
    }
    /// The layout the numbers in these tests are for.
    static var usual: Choices {
        var c = Choices()
        c.width = 42
        c.text = 1600
        c.steady = false
        return c
    }
    static var passed = 0, failed = 0
    static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
        ok ? (passed += 1) : (failed += 1)
        print(ok ? "ok  " : "FAIL", what, detail.isEmpty ? "" : "(\(detail))")
    }
    static func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    static let pose = OSAllocatedUnfairLock<(Double, Double, Double)?>(initialState: (0, 0, 0))  // yaw, pitch, turning °/s
    /// What is open now, so it can be put away properly when someone comes back.
    static var running: Workspace?, bare: Screens?, stopping = false
    /// Someone came back: put everything away in order, then stop. Quitting on the spot pulled four screens out from under macOS while
    /// it was recording them. That came one second before a Mac hung once, and only the power button helped.
    static func guardUser() {
        let t = Thread {
            while true {
                Thread.sleep(forTimeInterval: 0.3)
                guard CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) < 0.6 else {
                    continue
                }
                print("STOPPED: someone is using the Mac")
                Task { @MainActor in
                    stopping = true
                    await eye?.end()
                    await running?.close(byHand: true)
                    await bare?.close()
                    await wait(1)
                    exit(3)
                }
                Thread.sleep(forTimeInterval: 15)
                exit(3)  // stuck: nothing more can be done from here
            }
        }
        t.start()
    }
    /// These tests move the Mac's screens and pointer, so they wait until nobody has touched the Mac for a while.
    static func quiet() async {
        var told = false
        while true {
            let s = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
            if s > 45 {
                guardUser()
                return
            }
            if !told {
                print("     waiting until the Mac isn't being used")
                told = true
            }
            await wait(3)
        }
    }
    static func run() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let a = NSApplication.shared
        a.setActivationPolicy(.accessory)
        Task {
            if CommandLine.arguments.contains("timing") {
                await timing()
                exit(0)
            }
            let before = layout(), windowsBefore = windows()
            await all()
            // These draw off screen and never touch the Mac's screens, so there is nothing to put back.
            if ["room", "draw", "window"].contains(where: CommandLine.arguments.contains) {
                print("\(passed) passed, \(failed) failed")
                exit(failed == 0 ? 0 : 1)
            }
            await wait(3)
            check(layout() == before, "your own screen layout is back", layout().joined(separator: "; "))
            let now = windows(), moved = windowsBefore.filter { now[$0.key] != nil && now[$0.key] != $0.value }
            check(moved.isEmpty, "your windows are back where they were", "\(moved.count) of \(windowsBefore.count) moved")
            print("\(passed) passed, \(failed) failed")
            exit(failed == 0 ? 0 : 1)
        }
        a.run()
    }
    /// A real head looking around, with the sensor at its true angle. Does the room stay put, wherever you were looking when you recentred?
    static func room() {
        let R = Double.pi / 180
        func head(_ y: Double, _ p: Double, _ lean: Double) -> simd_quatd {
            let f = SIMD3(cos(-y * R) * cos(p * R), sin(-y * R) * cos(p * R), sin(p * R)), r = SIMD3(sin(-y * R), -cos(-y * R), 0)
            return simd_quatd(simd_double3x3(columns: (r, simd_cross(f, r), f))) * simd_quatd(angle: lean * R, axis: [0, 0, 1])
        }
        for (name, tilt, limit) in [("the sensor angle is exact", -37.5, 0.5), ("it is 2° wrong", -39.5, 26.0)] {
            var worst = 0.0, twist = 0.0
            for (up, lean) in [(0.0, 0.0), (-20, 0), (-20, 6), (15, -5)] {
                let q0 = head(0, up, lean) * Head.mount(-37.5).inverse, a = HeadView.angles(Head.view(q: q0, tilt: tilt, zero: 0)),
                    zero = -a.yaw * R, spot = Place(yaw: 0, pitch: a.pitch, distance: 1).center, real = head(0, up, lean).act([0, 0, 1])
                for y in stride(from: -40.0, through: 40, by: 10) {
                    for p in stride(from: -15.0, through: 15, by: 5) {
                        for more in [0.0, 8] {
                            let h = head(y, up + p, lean + more), v = Head.view(q: h * Head.mount(-37.5).inverse, tilt: tilt, zero: zero),
                                d = v * spot, e = h.inverse.act(real)
                            guard d.z > 0.5 else { continue }
                            worst = max(worst, 2028 * hypot(d.x / d.z - e.x / e.z, d.y / d.z + e.y / e.z))
                            let u = v * SIMD3(0, 1, 0), w = h.inverse.act([0, 0, 1])
                            twist = max(twist, abs(atan2(u.x, u.y) - atan2(w.x, -w.y)) / R)
                        }
                    }
                }
            }
            check(
                worst < limit * 3, "screens stay fixed in the room in every direction, when \(name)",
                String(format: "%.1f px and %.1f° twist at worst", worst, twist))
        }
        let q = head(25, 0, 3) * Head.mount(-36.2).inverse
        check(
            abs((Head.tilt(level: q) ?? 0) + 36.2) < 0.1, "the mirror check finds the sensor's angle",
            String(format: "%.2f°, really -36.2°", Head.tilt(level: q) ?? 0))
    }
    static func layout() -> [String] {
        Screens.online().sorted().map { "\($0) \(CGDisplayBounds($0)) \(CGDisplayCopyDisplayMode($0)?.pixelWidth ?? 0)" }
    }
    static func windows() -> [Int: CGRect] {
        var o: [Int: CGRect] = [:]
        for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        where w[kCGWindowLayer as String] as? Int == 0 {
            if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                let n = w[kCGWindowNumber as String] as? Int
            {
                o[n] = r
            }
        }
        return o
    }

    static func all() async {
        let folder = URL(fileURLWithPath: CommandLine.arguments.last!)
        if CommandLine.arguments.contains("window") {
            await window(folder)
            return
        }
        if CommandLine.arguments.contains("draw") {
            drawing()
            await letters(folder)
            await gentle()
            return
        }
        if CommandLine.arguments.contains("room") {
            room()
            arranging()
            upright()
            upgrading()
            steadying()
            resting()
            drawing()
            await camera(folder)
            return
        }
        await quiet()
        guard
            let fake = Screens.make(
                "Pretend Glasses", serial: 99, size: CGSize(width: 1920, height: 1080),
                hz: Double(ProcessInfo.processInfo.environment["HZ"] ?? "120")!, sharp: false)
        else {
            check(false, "pretend glasses")
            return
        }
        await wait(2)
        if CommandLine.arguments.contains("screens") {
            await only(fake.displayID)
            withExtendedLifetime(fake) {}
            return
        }
        Workspace.glassesName = "pretend"
        let
            w = Workspace(head: { t in
                pose.withLock {
                    $0.map { $0.2 < 0 ? sway(t) : HeadView.matrix(yaw: $0.0 + ($0.2 == 0 ? 0 : 10 * sin(t * 3)), pitch: $0.1) }
                }
            }), was = w.choices
        w.choices = usual
        running = w
        w.choices.screens = Int(ProcessInfo.processInfo.environment["SCREENS"] ?? "3")!
        let t0 = CACurrentMediaTime()
        await w.open()
        print("     opened in", CACurrentMediaTime() - t0)
        check(w.phase == .on, "the workspace starts", w.problem ?? "")
        guard w.phase == .on, let r = w.renderer else { return }
        print(layout().joined(separator: "\n"))
        let panes = r.setup.panes
        check(panes.count == 3 && panes[1].bounds.origin == .zero, "three screens, middle one is the main screen")
        let g = CGDisplayBounds(fake.displayID)
        check(
            !panes.contains { $0.bounds.insetBy(dx: -1, dy: 0).intersects(g) || $0.bounds.insetBy(dx: 0, dy: -1).intersects(g) },
            "the pointer can't slip onto the glasses' own screen", "\(g)")

        if CommandLine.arguments.contains("text") {
            await text(w, r)
            await w.close(byHand: true)
            w.choices = was
            await wait(1)
            withExtendedLifetime(fake) {}
            return
        }
        if CommandLine.arguments.contains("upright") {
            await stand(w, r)
            await w.close(byHand: true)
            w.choices = was
            await wait(1)
            withExtendedLifetime(fake) {}
            return
        }
        eye = Capture(fake.displayID, size: CGSize(width: 1920, height: 1080), hz: 120)
        do { try await eye!.start() } catch { check(false, "watching the glasses") }
        if CommandLine.arguments.contains("count") {
            await count(w, r)
            await eye?.end()
            await w.close(byHand: true)
            w.choices = was
            await wait(1)
            withExtendedLifetime(fake) {}
            return
        }
        // A page with text and one coloured mark on each screen.
        var pages: [NSWindow] = []
        let colours: [NSColor] = [
            .init(srgbRed: 1, green: 0, blue: 0, alpha: 1), .init(srgbRed: 0, green: 1, blue: 0, alpha: 1),
            .init(srgbRed: 0, green: 0, blue: 1, alpha: 1),
        ]
        for (i, p) in panes.enumerated() {
            guard let s = NSScreen.screens.first(where: { Workspace.id($0) == p.capture.display }) else {
                check(false, "screen \(i) known to apps")
                continue
            }
            check(s.backingScaleFactor == 2, "\(s.localizedName) has sharp text")
            let n = NSWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
            n.level = .popUpMenu
            n.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            n.isReleasedWhenClosed = false
            n.contentView = Page(colours[i])
            n.setFrame(s.frame, display: true)
            n.orderFrontRegardless()
            pages.append(n)
        }
        if CommandLine.arguments.contains("scene") {
            await scene(w, r, folder, fake.displayID)
            pages.forEach { $0.orderOut(nil) }
            await eye?.end()
            await w.close(byHand: true)
            w.choices = was
            await wait(1)
            withExtendedLifetime(fake) {}
            return
        }
        if CommandLine.arguments.contains("power") {
            await eye?.end()
            eye = nil
            await power(r, pages)
            pages.forEach { $0.orderOut(nil) }
            await w.close(byHand: true)
            w.choices = was
            await wait(1)
            withExtendedLifetime(fake) {}
            return
        }
        if CommandLine.arguments.contains("soak") {  // everyday disturbances while the head swings
            pages.forEach { ($0.contentView as? Page)?.animate() }
            pose.withLock { $0 = (0, 0, 60) }
            await wait(1)
            _ = r.takeStats()
            r.change { $0.pulse = 0 }
            var last = eye!.frame.number, lastAt = CACurrentMediaTime(), gaps: [Double] = [], extra: NSWindow?, step = 0, from = last,
                begin = lastAt
            while CACurrentMediaTime() - begin < 24 {
                let n = eye!.frame.number, now = CACurrentMediaTime()
                if n != last {
                    if now - lastAt > 0.05 { gaps.append(now - lastAt) }
                    last = n
                    lastAt = now
                }
                if Int((now - begin) * 2) > step {
                    step += 1
                    CGWarpMouseCursorPosition(CGPoint(x: Double.random(in: -1500...3100), y: Double.random(in: 50...850)))
                    if step % 4 == 0 {
                        extra?.orderOut(nil)
                        let e = NSWindow(
                            contentRect: CGRect(x: 200, y: 200, width: 700, height: 400), styleMask: [.titled, .closable],
                            backing: .buffered, defer: false)
                        e.isReleasedWhenClosed = false
                        e.level = .screenSaver
                        e.orderFrontRegardless()
                        extra = e
                    }
                    if step % 10 == 0 {
                        Thread.sleep(forTimeInterval: 0.7)
                        lastAt = CACurrentMediaTime()
                        last = eye!.frame.number
                    }  // the app's own main thread gets stuck
                    if step % 6 == 0 { w.resize(step % 12 == 0 ? 2 : -2) }
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            let s = r.takeStats()
            extra?.orderOut(nil)
            print(
                String(
                    format:
                        "%d drawn a second, %d reached the glasses, %d stalls over 50 ms (longest %.0f ms), %d missed, %d crowded, %d handed over late, %d repeated, own work %.2f ms, graphics %.2f ms, restarts %d",
                    s.frames / 24, (last - from) / 24, gaps.count, (gaps.max() ?? 0) * 1000, s.missed, s.crowded, s.slow, s.repeated,
                    s.work / Double(max(1, s.frames)) * 1000, s.gpu / Double(max(1, s.frames)) * 1000, r.restarts))
            await swing(fake.displayID, r)
            pages.forEach { $0.orderOut(nil) }
            await eye?.end()
            await w.close(byHand: true)
            w.choices = was
            await wait(1)
            withExtendedLifetime(fake) {}
            return
        }
        CGWarpMouseCursorPosition(CGPoint(x: 1200, y: 640))
        await wait(1.5)
        for (i, yaw, pitch) in [(1, 0.0, 0.0), (1, 9, 4), (0, -43.5, 0), (2, 43.5, 0), (2, 35, -5)] {
            pose.withLock { $0 = (yaw, pitch, 0) }
            await wait(0.4)
            guard let shot = await photo(fake.displayID) else {
                check(false, "picture of the glasses")
                continue
            }
            try? shot.representation(using: .png, properties: [:])?.write(
                to: folder.appending(path: "look_\(i)_\(Int(yaw))_\(Int(pitch)).png"))
            let l = Lens(size: CGSize(width: 1920, height: 1080), diagonal: 57), p = panes[i], k = p.size.width / 1600
            guard let m = l.mapping(p.place, p.size, look: Look(m: HeadView.matrix(yaw: yaw, pitch: pitch), neck: true)) else {
                check(false, "in view")
                continue
            }
            let q = Lens.apply(m, CGPoint(x: 800 * k, y: 450 * k)), want = CGPoint(x: q.x, y: 1080 - q.y), got = find(shot, i)
            check(
                got.map { hypot($0.x - want.x, $0.y - want.y) < 1.5 } ?? false,
                "screen \(i) is exactly where it should be, looking \(Int(yaw))°, \(Int(pitch))°",
                got.map { String(format: "%.1f px off", hypot($0.x - want.x, $0.y - want.y)) } ?? "not found")
        }
        // Sharpness: how much of the black/white difference survives in fine stripes.
        pose.withLock { $0 = (0, 0, 0) }
        await wait(0.4)
        if let s = await photo(fake.displayID) {
            for (n, row) in [(4, 0), (3, 1), (2, 2)] {
                let c = contrast(s, row)
                check(c > (n == 4 ? 0.75 : n == 3 ? 0.5 : 0), "stripes of \(n) half-points stay clear", String(format: "%.0f%%", c * 100))
            }
        }

        // Busy: moving pictures on every screen while the head turns.
        pages.forEach { ($0.contentView as? Page)?.animate() }
        pose.withLock { $0 = (0, 0, 60) }
        await wait(1)
        await swing(fake.displayID, r)
        w.choices.steady = true
        await wait(0.3)
        await swing(fake.displayID, r)
        w.choices.steady = false
        await wait(0.3)
        let d0 = pages.map { ($0.contentView as! Page).drawn }
        _ = r.takeStats()
        let c0 = cpu(), f0 = panes.map { $0.capture.frame.number }
        await wait(10)
        let s = r.takeStats(), n = Double(max(1, s.frames)), c1 = cpu(), f1 = panes.map { $0.capture.frame.number }
        print("     pages drawn a second", zip(d0, pages).map { (($1.contentView as! Page).drawn - $0) / 10 })
        check(
            n / 10 > 115, "smooth at 120 a second while everything moves",
            String(format: "%.0f a second, %d missed, longest gap %.0f ms", n / 10, s.missed, s.worst * 1000))
        check(Double(s.missed) / n < 0.01, "almost no missed pictures", "\(s.missed) of \(s.frames)")
        check(s.gpu / n < 0.005, "graphics chip has room to spare", String(format: "%.1f of 8.3 ms", s.gpu / n * 1000))
        print(
            String(
                format:
                    "     drawn %.0f ms before being seen own work %.2f ms, processor %.0f%%, screens update %@ a second, capture %.0f ms behind, memory %.0f MB",
                s.ahead / n * 1000, s.work / n * 1000, (c1 - c0) / 10 * 100, zip(f0, f1).map { "\(($1 - $0) / 10)" }.joined(separator: "/"),
                panes.map(\.capture.frame.lag).max()! * 1000, Workspace.memory()))

        // No head tracking: the view goes to the pointer's screen.
        pose.withLock { $0 = nil }
        await wait(0.2)
        CGWarpMouseCursorPosition(CGPoint(x: 2400, y: 450))
        await wait(1.5)
        check(
            abs(HeadView.angles(r.look.m).yaw - 43.5) < 1, "without head tracking, the view follows the pointer",
            String(format: "%.1f°", HeadView.angles(r.look.m).yaw))
        pose.withLock { $0 = (-40, 0, 0) }
        await wait(0.3)
        w.fetchPointer()
        await wait(0.2)
        check(panes[0].bounds.contains(CGEvent(source: nil)!.location), "the pointer comes to the screen you look at")
        w.resize(6)
        await wait(0.2)
        check(abs(r.setup.panes[0].place.yaw + 49.5) < 0.01, "making them bigger moves the side screens out")
        w.resize(-6)
        await handling(w, r, pages, folder, fake.displayID)
        pages.forEach { $0.orderOut(nil) }
        await eye?.end()
        await w.close(byHand: true)
        await wait(1)
        check(w.phase == .off, "stops")
        w.choices = was
        withExtendedLifetime(fake) {}
    }

    /// Picking a screen up with your eyes, bringing screens round, and the pointer.
    static func handling(_ w: Workspace, _ r: Renderer, _ pages: [NSWindow], _ folder: URL, _ id: CGDirectDisplayID) async {
        func here(_ i: Int) -> (Double, Double) {
            let p = r.setup.panes[i].place, s = r.shown
            return (Place.wrap(p.yaw + s.swing), p.pitch + s.lift)
        }
        pose.withLock { $0 = (43, 0, 0) }
        await wait(0.3)
        w.grab()
        check(w.holding && r.setup.held == 2, "picks up the screen you look at")
        pose.withLock { $0 = (4, 26, 0) }
        await wait(0.8)
        if let s = await photo(id) { try? s.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "holding.png")) }
        let g0 = CGDisplayBounds(r.setup.panes[2].capture.display)
        w.grab()
        let t = CACurrentMediaTime()
        while CGDisplayBounds(r.setup.panes[2].capture.display) == g0, CACurrentMediaTime() - t < 5 { await wait(0.05) }
        await wait(0.6)
        let b = CGDisplayBounds(r.setup.panes[2].capture.display)
        check(
            !w.holding && abs(here(2).0) < 1 && here(2).1 > 24, "puts it down above the main screen, lined up",
            String(format: "%.1f°, %.1f°", here(2).0, here(2).1))
        check(
            b.origin == CGPoint(x: 0, y: -900) && r.setup.panes[2].bounds == b && r.setup.panes[1].bounds.origin == .zero,
            "the pointer now goes up to reach it", "\(b)")
        check(
            NSScreen.screens.allSatisfy { !$0.localizedName.hasPrefix("Widefield") || $0.backingScaleFactor == 2 },
            "still sharp after moving")
        // The pointer comes along when you start moving the mouse.
        pose.withLock { $0 = (0, 0, 0) }
        await wait(1.5)
        CGWarpMouseCursorPosition(CGPoint(x: -800, y: 400))
        await wait(0.1)
        CGWarpMouseCursorPosition(CGPoint(x: -800, y: 400))
        await wait(1.5)
        CGWarpMouseCursorPosition(CGPoint(x: -790, y: 400))
        let t3 = CACurrentMediaTime()
        while !r.setup.panes[1].bounds.contains(CGEvent(source: nil)!.location), CACurrentMediaTime() - t3 < 1 { await wait(0.02) }
        check(r.setup.panes[1].bounds.contains(CGEvent(source: nil)!.location), "the pointer comes to you when you move the mouse")
        if let s = await photo(id) { try? s.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "ring.png")) }
        CGWarpMouseCursorPosition(CGPoint(x: 700, y: 400))
        await wait(0.1)
        let q = CGEvent(source: nil)!.location
        check(abs(q.x - 700) < 2, "and stays free after that")
        w.turn(-1)
        await wait(1.2)
        check(
            abs(here(0).0) < 0.1 && abs(here(0).1) < 0.1, "brings the next screen round to you",
            String(format: "%.1f°, %.1f°", here(0).0, here(0).1))
        w.bring(3)
        await wait(1.2)
        check(
            abs(here(2).0) < 0.1 && r.setup.panes[2].bounds.contains(CGEvent(source: nil)!.location), "a number key brings that screen",
            String(format: "%.1f°", here(2).0))
        w.bring(1)
        await wait(1.2)
        w.turn(1)
        await wait(1.2)
        w.tidyUp()
        let t2 = CACurrentMediaTime()
        while CGDisplayBounds(r.setup.panes[2].capture.display).minX != 1600, CACurrentMediaTime() - t2 < 5 { await wait(0.05) }
        await wait(0.6)
        check(r.setup.panes.map(\.bounds.minX) == [-1600, 0, 1600], "side by side again")
        // Reading.
        CGWarpMouseCursorPosition(CGPoint(x: 700, y: 400))
        pose.withLock { $0 = (43.5, 0, 0) }
        await wait(0.4)
        w.read()
        await wait(0.5)
        w.read()
        await wait(0.3)
        check(
            w.reading == .whole && r.setup.panes[2].bounds.contains(CGEvent(source: nil)!.location), "reading takes the screen you look at")
        CGWarpMouseCursorPosition(CGPoint(x: 1900, y: 700))
        pose.withLock { $0 = (-20, 9, 0) }
        await wait(1.2)
        if let s = await photo(id) {
            let m = find(s, 2)
            check(
                m.map { hypot($0.x - 960, $0.y - 540) < 2 } ?? false, "it fills the glasses and holds still when the head turns",
                m.map { "\(Int($0.x)), \(Int($0.y))" } ?? "not found")
        }
        w.turn(-1)
        await wait(0.5)
        if let s = await photo(id) { check(find(s, 1) != nil, "the arrows change the screen while reading") }
        w.resize(2)
        await wait(0.3)
        check(w.reading == .close && r.setup.zoom == 2.5, "bigger while reading goes closer")
        w.resize(-2)
        w.flip()
        await wait(0.3)
        check(w.choices.dark == [0] && r.setup.panes[1].dark, "light and dark change places")
        w.flip()
        await wait(3)
        _ = r.takeStats()
        pages.forEach { ($0.contentView as? Page)?.stop() }
        await wait(2)
        let e = r.takeStats()
        check(e.rested > e.frames * 3, "rests while reading", "\(e.frames / 2) drawn a second")
        w.read()
        w.read()
        await wait(0.4)
        check(w.reading == .off, "and back to the room")
        w.check()
        await wait(0.3)
        if let s = await photo(id) {
            let v = (490..<610).map { x -> Int in
                var q = [Int](repeating: 0, count: 5)
                s.getPixel(&q, atX: x, y: 240)
                return q[1]
            }
            check(zip(v, v.dropFirst()).allSatisfy { abs($0 - $1) > 240 }, "single dots really reach the glasses' screen untouched")
        }
        w.check()
        pose.withLock { $0 = (0, 0, 0) }
        await wait(0.4)
        // Resting: nothing changes, so almost nothing is drawn, but the first movement shows at once.
        r.change {
            $0.swing = 0
            $0.lift = 0
        }
        pages.forEach { ($0.contentView as? Page)?.stop() }
        await wait(1.5)
        _ = r.takeStats()
        await wait(2)
        let s = r.takeStats()
        check(s.rested > s.frames, "rests when nothing changes", "\(s.frames / 2) drawn a second, \(s.rested / 2) skipped")
    }
    /// Bigger text on the same screens.
    static func text(_ w: Workspace, _ r: Renderer) async {
        for x in [1280.0, 1920, 1600] {
            let t = CACurrentMediaTime()
            w.choices.text = x
            while !(r.setup.panes.count == 3 && r.setup.panes.allSatisfy { $0.bounds.width == x }), CACurrentMediaTime() - t < 14 {
                await wait(0.05)
            }
            let d = CACurrentMediaTime() - t
            await wait(0.5)
            if r.setup.panes.first.map({ Double($0.bounds.width) }) != x { print(layout(), r.setup.panes.map(\.bounds)) }
            check(
                w.phase == .on
                    && r.setup.panes.map(\.bounds) == (-1...1).map { CGRect(x: Double($0) * x, y: 0, width: x, height: x * 9 / 16) }
                    && r.setup.panes.allSatisfy { CGDisplayCopyDisplayMode($0.capture.display)?.pixelWidth == Int(x) * 2 },
                "text size: \(Int(x)) points wide", String(format: "%.1f s", d))
        }
    }

    /// How often a picture is really needed, 120 times a second for 20 seconds, and never more than a quarter pixel behind.
    static func resting() {
        let kinds: [(String, @Sendable (Double) -> simd_double3x3, ClosedRange<Double>)] = [
            ("reading", { sway($0) }, 0...75),
            ("head resting on the chair", { HeadView.matrix(yaw: 0.03 * sin($0), pitch: 0.02 * sin($0 * 0.8)) }, 0...12),
            ("looking around", { HeadView.matrix(yaw: 30 * sin($0), pitch: 5 * sin($0 * 1.3)) }, 105...120),
        ]
        for (name, head, ok) in kinds {
            guard let r = try? Renderer(head: head) else { return }
            r.change { $0.extraDelay = 0 }
            var n = 0, shown = head(0), worst = 0.0
            for i in 0..<2400 {
                let t = Double(i) / 120, v = head(t)
                if r.worthDrawing(t) {
                    n += 1
                    shown = v
                }
                let d = v * shown.transpose
                worst = max(worst, hypot(d[2].x, d[2].y) * 2028)
            }
            check(
                ok.contains(Double(n) / 20) && worst < 0.26, "draws only what is needed: \(name)",
                String(format: "%.0f of 120 a second, %.2f pixels behind at most", Double(n) / 20, worst))
        }
    }

    /// The same page in each way of looking at it: is the close view really untouched, and how do the letters compare?
    static func letters(_ folder: URL) async {
        guard let r = try? Renderer(head: { _ in HeadView.matrix(yaw: 0.2, pitch: 0.1) }) else { return }
        func page(_ points: Double) -> Capture {
            let c = Capture(UInt32(9100 + Int(points) / 10), size: .zero), w = Int(points) * 2, h = w * 9 / 16
            var b: CVPixelBuffer?
            CVPixelBufferCreate(
                nil, w, h, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
            CVPixelBufferLockBaseAddress(b!, [])
            let g = CGContext(
                data: CVPixelBufferGetBaseAddress(b!), width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(b!), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            g.scaleBy(x: 2, y: 2)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: false)
            NSColor.white.setFill()
            CGRect(x: 0, y: 0, width: points, height: points).fill()
            let words = "Periodic-frequent patterns discover regularities in very large temporal databases. "
            for i in 0..<40 {
                (words + words + words as NSString).draw(
                    at: CGPoint(x: 30, y: points * 9 / 16 - 40 - Double(i) * 21),
                    withAttributes: [
                        .font: NSFont(name: "Times New Roman", size: 13) ?? .systemFont(ofSize: 13), .foregroundColor: NSColor.black,
                    ])
            }
            NSGraphicsContext.restoreGraphicsState()
            CVPixelBufferUnlockBaseAddress(b!, [])
            c.pretend(b!)
            return c
        }
        func look(_ c: Capture, _ points: Double, width: Double, diagonal: Double, _ f: (inout Renderer.Setup) -> Void) -> CVPixelBuffer? {
            var b: CVPixelBuffer?
            CVPixelBufferCreate(
                nil, 1920, 1080, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1920, height: 1080, mipmapped: false)
            d.usage = .renderTarget
            d.storageMode = .shared
            guard let b,
                let o = r.device.makeTexture(descriptor: d, iosurface: CVPixelBufferGetIOSurface(b)!.takeUnretainedValue(), plane: 0)
            else { return nil }
            let w = 2 * Lens.pointsPerMetre * 2 * tan(width * .pi / 360)
            r.change {
                $0 = .init()
                $0.diagonal = diagonal
                $0.panes = [
                    .init(
                        capture: c, bounds: CGRect(x: 0, y: 0, width: points, height: points * 9 / 16), place: Place(),
                        size: CGSize(width: w, height: w * 9 / 16))
                ]
                f(&$0)
            }
            r.jump()
            r.draw(o, target: 0)
            return b
        }
        func rows(_ b: CVPixelBuffer) -> (UnsafeMutablePointer<UInt8>, Int) {
            (CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRow(b))
        }
        let c = page(1600), src = c.frame.image!
        if let b = look(
            c, 1600, width: 42, diagonal: 57,
            {
                $0.reading = .close
                $0.zoom = 2
            })
        {
            CVPixelBufferLockBaseAddress(b, .readOnly)
            CVPixelBufferLockBaseAddress(src, .readOnly)
            let (p, n) = rows(b), (q, m) = rows(src), o = r.readerCorner, left = Int(-o.x), top = Int(1800 + o.y - 1080)
            var wrong = 0
            for y in 0..<1080 {
                for x in 0..<1920 { if abs(Int(p[y * n + x * 4 + 1]) - Int(q[(y + top) * m + (x + left) * 4 + 1])) > 1 { wrong += 1 } }
            }
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            check(wrong == 0, "the close view is dot for dot what macOS drew", "\(wrong) of 2 million dots differ")
        }
        let big = page(1280), mid = page(1440)
        let shots: [(String, CVPixelBuffer?)] = [
            ("1 how it ended: 3 small screens", look(mid, 1440, width: 27.4, diagonal: 64) { $0.sharp = 0.35 }),
            ("2 54 degrees, normal text", look(c, 1600, width: 54, diagonal: 57) { $0.sharp = 0.35 }),
            ("3 reading, whole", look(c, 1600, width: 42, diagonal: 57) { $0.reading = .whole }),
            ("4 reading, whole, largest text", look(big, 1280, width: 42, diagonal: 57) { $0.reading = .whole }),
            (
                "5 reading, close, 2 dots a point",
                look(c, 1600, width: 42, diagonal: 57) {
                    $0.reading = .close
                    $0.zoom = 2
                }
            ), ("5b reading, close, 2.5 dots a point", look(c, 1600, width: 42, diagonal: 57) { $0.reading = .close }),
            (
                "6 reading, whole, dark",
                look(c, 1600, width: 42, diagonal: 57) {
                    $0.reading = .whole
                    $0.panes[0].dark = true
                }
            ),
        ]
        let sheet = NSImage(size: CGSize(width: 1000, height: 150 * shots.count))
        sheet.lockFocus()
        for (i, s) in shots.enumerated() {
            guard let b = s.1 else { continue }
            let ci = CIImage(cvPixelBuffer: b).cropped(to: CGRect(x: 710, y: 500, width: 500, height: 60))
            if let g = CIContext().createCGImage(ci, from: ci.extent) {
                NSGraphicsContext.current?.imageInterpolation = .none
                NSImage(cgImage: g, size: CGSize(width: 1000, height: 120)).draw(
                    in: CGRect(x: 0, y: 150 * (shots.count - 1 - i), width: 1000, height: 120))
                (s.0 as NSString).draw(
                    at: CGPoint(x: 6, y: 150 * (shots.count - 1 - i) + 124),
                    withAttributes: [.font: NSFont.boldSystemFont(ofSize: 18), .foregroundColor: NSColor.systemOrange])
            }
        }
        sheet.unlockFocus()
        if let d = sheet.tiffRepresentation, let b = NSBitmapImageRep(data: d) {
            try? b.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "letters.png"))
        }
        if let k = Card.make(r, CGSize(width: 1920, height: 1080)), let b = look(c, 1600, width: 42, diagonal: 57, { $0.card = k }) {
            save(b, folder.appending(path: "card.png"))
            CVPixelBufferLockBaseAddress(b, .readOnly)
            let (p, n) = rows(b)
            let v = (0..<1920).map { Double(p[(540 - 300) * n + $0 * 4 + 1]) }
            check(zip(v[..<790], v[1..<790]).allSatisfy { abs($0 - $1) > 250 }, "the clarity check sends single dots untouched")
            // What someone with blurry eyes would see of the band, with and without the glasses resizing it.
            func seen(_ x0: Int, _ x1: Int, _ scale: Double) -> (light: Double, waves: Double) {
                let out = (Int(Double(x0) * scale)..<Int(Double(x1) * scale)).map { i -> Double in
                    let x = (Double(i) + 0.5) / scale - 0.5, a = max(0, min(1918, Int(x)))
                    return pow((v[a] + (v[a + 1] - v[a]) * max(0, min(1, x - Double(a)))) / 255, 2.2)
                }
                let g = (-12...12).map { exp(-Double($0 * $0) / 32) },
                    soft = out.indices.dropFirst(16).dropLast(16).map { i in
                        zip(-12...12, g).map { out[i + $0] * $1 }.reduce(0, +) / g.reduce(0, +)
                    }
                return (soft.reduce(0, +) / Double(soft.count), (soft.max()! - soft.min()!))
            }
            func sign(_ s: Double) -> Double {
                let band = seen(100, 760, s), box = seen(810, 1110, s)
                return max(box.light / band.light - 1, band.waves / band.light)
            }
            check(
                sign(1) < 0.03 && [0.98, 0.95, 0.9, 0.8, 0.7].allSatisfy { sign($0) > 0.15 },
                "the check shows resizing even to blurry eyes",
                "difference in brightness: untouched "
                    + [1, 0.98, 0.95, 0.9, 0.8, 0.7].map { String(format: "%.0f%%", sign($0) * 100) }.joined(separator: ", "))
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        // Panning: the pointer always stays in view.
        var at = CGPoint.zero, ok = true
        for i in 0..<400 {
            let q = CGPoint(x: 1600 + 1590 * sin(Double(i) * 0.31), y: 900 + 890 * cos(Double(i) * 0.17))
            at = Renderer.corner(at, big: CGSize(width: 3200, height: 1800), view: CGSize(width: 1920, height: 1080), pointer: q)
            let e = CGPoint(x: q.x + at.x, y: q.y + at.y)
            if !(0...1920).contains(e.x) || !(0...1080).contains(e.y) || at.x > 0 || at.x < -1280 || at.x != at.x.rounded() { ok = false }
        }
        check(ok, "the pointer stays in view, and the page only moves by whole dots")
    }
    /// The camera link gives up after one try.
    static func gentle() async {
        EyeLink.addresses = ["127.0.0.1"]
        EyeLink.videoPort = 1
        EyeLink.controlPort = 1
        EyeLink.tries = 1
        let n = OSAllocatedUnfairLock(initialState: 0)
        EyeLink.shared.onNote = { _ in n.withLock { $0 += 1 } }
        await EyeLink.shared.want(.view, true)
        await wait(6)
        await EyeLink.shared.want(.view, false)
        let o = await EyeLink.shared.orders.count
        check(n.withLock { $0 } == 1 && o == 0, "asks the camera once, not again and again", "\(n.withLock { $0 }) tries")
    }
    /// How long the graphics chip needs for one picture, with nothing shown anywhere.
    static func drawing() {
        guard let r = try? Renderer(head: { HeadView.matrix(yaw: 3 * sin($0 * 2), pitch: 2) }) else { return }
        func paper(_ i: Int) -> Capture {
            let c = Capture(UInt32(9000 + i), size: .zero)
            var b: CVPixelBuffer?
            CVPixelBufferCreate(
                nil, 3200, 1800, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
            CVPixelBufferLockBaseAddress(b!, [])
            memset(CVPixelBufferGetBaseAddress(b!)!, 200, CVPixelBufferGetDataSize(b!))
            CVPixelBufferUnlockBaseAddress(b!, [])
            c.pretend(b!)
            return c
        }
        let l = Workspace.usual(3, width: 42)
        r.change {
            $0.panes = l.enumerated().map {
                .init(
                    capture: paper($0.offset), bounds: CGRect(x: ($0.offset - 1) * 1600, y: 0, width: 1600, height: 900),
                    place: Place(yaw: $0.element.yaw), size: Workspace.size(42))
            }
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1920, height: 1080, mipmapped: false)
        d.usage = .renderTarget
        guard let o = r.device.makeTexture(descriptor: d) else { return }
        for i in 0..<60 { r.draw(o, target: Double(i) / 120) }
        _ = r.takeStats()
        let t = CACurrentMediaTime()
        for i in 0..<600 { r.draw(o, target: Double(i) / 120) }
        let s = r.takeStats(), ms = s.gpu / 600 * 1000
        check(
            ms < 5, "drawing one picture",
            String(format: "%.2f ms of graphics, %.2f ms in all", ms, (CACurrentMediaTime() - t) / 600 * 1000))
    }

    /// Moving screens about, and settings from before there were any.
    static func arranging() {
        let old = #"{"screens":2,"width":53.62,"diagonal":57,"extraDelay":0,"brightness":1,"auto":true,"version":2}"#,
            c = try? JSONDecoder().decode(Choices.self, from: Data(old.utf8))
        check(
            c?.screens == 2 && c?.width == 53.62 && c?.extraDelay == 0 && c?.text == 1440 && c?.room == .off,
            "settings from the last version are kept")
        let u = Workspace.usual(2, width: 54)
        func clear(_ s: [Spot]) -> Bool {
            let p = s.map { (Place(yaw: $0.yaw, pitch: $0.pitch), Workspace.size(54 * $0.scale)) }
            return !p.indices.contains { i in p.indices.contains { $0 > i && Layout.overlaps(p[i].0, p[i].1, p[$0].0, p[$0].1, gap: 0.3) } }
        }
        var worst = 0
        for y in stride(from: -80.0, through: 80, by: 7) {
            for q in stride(from: -40.0, through: 40, by: 6) {
                var s = u
                s[1] = Spot(yaw: y, pitch: q)
                if !clear(Workspace.tidy(s, moved: 1, width: 54)) { worst += 1 }
            }
        }
        check(worst == 0, "a screen put down on another one moves aside", "\(worst) still overlap")
        func at(_ a: Spot, _ b: Spot? = nil) -> String {
            let z = Workspace.span(54, tall: false), c = Screens.cells([(-1, a, z), (0, Spot(), z)] + (b.map { [(1, $0, z)] } ?? []))
            return [-1, 1].compactMap { c[$0].map { "\($0.x),\($0.y)" } }.joined(separator: " ")
        }
        check(
            at(Spot(yaw: 2, pitch: 33)) == "0,-1" && at(Spot(yaw: 55)) == "1,0" && at(Spot(yaw: 55), Spot(yaw: 60, pitch: 2)) == "1,0 2,0",
            "the Mac puts a screen where you put it", at(Spot(yaw: 55), Spot(yaw: 60, pitch: 2)))
    }

    /// A made-up room, a made-up Eye that looks at it a little crooked and late, and a head that looks around. Does the painted room match the real one?
    static func camera(_ folder: URL) async {
        guard let r = try? Renderer(head: { _ in matrix_identity_double3x3 }) else {
            check(false, "graphics")
            return
        }
        let w = Room.width, h = Room.height
        // The truth, looked at with any camera, using the workspace's own drawing.
        func paper(_ mode: Room.Mode) -> Room? {
            let q = Head.mount(-37.5)
            return try? Room(
                device: r.device, queue: r.queue, eye: .init(turn: [q.imag.x, q.imag.y, q.imag.z, q.real]),
                past: { t in head.withLock { $0?(t) } }, travel: { walk.withLock { $0 } })
        }
        nonisolated(unsafe) let
            head = OSAllocatedUnfairLock<(@Sendable (Double) -> (view: simd_double3x3, rate: Double, restarts: Int)?)?>(initialState: nil),
            walk = OSAllocatedUnfairLock<(times: [Double], travel: [SIMD3<Double>])>(initialState: ([], []))
        guard let truth = wallpaper(r) else { return }
        let mountQ = Head.mount(-37.5),
            real = Room.Eye(
                focal: 792, stretch: 1.02, lag: 0.058,
                turn: {
                    let q = mountQ * simd_quatd(angle: 0.05, axis: simd_normalize([0.4, 1, 0.3]))
                    return [q.imag.x, q.imag.y, q.imag.z, q.real]
                }())
        // Slow looking around: left, right, up, down.
        @Sendable func look(_ t: Double) -> simd_double3x3 { HeadView.matrix(yaw: 62 * sin(t * 0.33), pitch: 17 * sin(t * 1.02)) }
        func sensor(_ t: Double) -> simd_quatd {
            let v = look(t)
            return simd_quatd(
                simd_double3x3(rows: [[0, 0, 1], [-1, 0, 0], [0, 1, 0]])
                    * simd_double3x3(columns: (v.transpose[0], -v.transpose[1], v.transpose[2]))) * mountQ.inverse
        }
        head.withLock {
            $0 = { t in
                let a = look(t - 0.005), b = look(t + 0.005)
                return (look(t), acos(max(-1, min(1, simd_dot(a.transpose[2], b.transpose[2])))) / 0.01, 1)
            }
        }
        guard let room = paper(.still) else {
            check(false, "room")
            return
        }
        let learned = OSAllocatedUnfairLock<Room.Eye?>(initialState: nil)
        room.onLearned = { e in learned.withLock { $0 = e } }
        var total = SIMD3<Double>.zero, was = sensor(0), times: [Double] = [], trip: [SIMD3<Double>] = []
        for i in 0..<30000 {
            let t = Double(i) / 500, q = sensor(t), d = was.inverse * q
            total += d.angle < 1e-12 ? .zero : d.axis * (d.angle > .pi ? d.angle - 2 * .pi : d.angle)
            was = q
            times.append(t)
            trip.append(total)
        }
        walk.withLock { [times, trip] in $0 = (times, trip) }
        room.begin(.still, tilt: -37.5, front: 0)
        var frames = 0, ended = 0.0
        let toView = real.toView(tilt: -37.5)
        for i in 1..<1700 {
            let t = Double(i) / 30, v = look(t - real.lag), cam = toView.transpose * v
            guard
                let b = shot(
                    r, truth, cam, Look(m: v, neck: true).eye, SIMD2(640 / real.focal, 360 / (real.focal * real.stretch)), 1280, 720,
                    0.75 + 0.2 * sin(t * 0.5))
            else { break }
            room.add(b, at: t)
            frames += 1
            while room.painting { try? await Task.sleep(for: .milliseconds(1)) }
            if room.stage == .done {
                ended = t
                break
            }
        }
        let e = room.eye
        check(
            e.learned && abs(e.focal - 792) < 12 && abs(e.lag - 0.058) < 0.008
                && ((e.toSensor.inverse * real.toSensor).angle * 180 / .pi) < 0.8, "learns how the Eye sits in the glasses",
            String(
                format: "focal %.0f of 792, %.0f of 58 ms, %.2f° off", e.focal, e.lag * 1000,
                (e.toSensor.inverse * real.toSensor).angle * 180 / .pi))
        check(learned.withLock { $0 } != nil, "remembers it")
        let off = (real.toSensor.inverse * e.toSensor), a = off.angle * 180 / .pi * off.axis
        print(String(format: "     camera direction off by %.2f° up/down, %.2f° sideways, %.2f° leaning", a.x, a.y, a.z))
        check(
            ended > 0, "the room is finished after looking around, then the camera goes off",
            String(format: "%.0f s, %d pictures", ended, frames))
        // Now look at the painted room and at the real one from the same place.
        r.change {
            $0.room = room
            $0.roomLight = 1
        }
        var worst = 0.0, sum = 0.0, n = 0.0, holes = 0
        for (y, p) in [(0.0, 0.0), (25, 5), (-30, -8), (50, 0), (-52, 6)] {
            let v = HeadView.matrix(yaw: y, pitch: p), l = Look(m: v, neck: true),
                lens = Lens(size: CGSize(width: 1280, height: 720), diagonal: 57), half = SIMD2(640 / lens.focal, 360 / lens.focal),
                flip = simd_double3x3(diagonal: [1, -1, 1])
            guard let a = shot(r, room.texture, flip * v, l.eye, half, 1280, 720, 1),
                let b = shot(r, truth, flip * v, l.eye, half, 1280, 720, 1), let pa = Room.patch(a), let pb = Room.patch(b)
            else { continue }
            if let d = pa.shift(since: pb) {
                let o = hypot(d.x, d.y) * 4 / lens.focal * 180 / .pi
                worst = max(worst, o)
                sum += o
                n += 1
            } else {
                worst = 99
            }
            holes += pa.pixels.filter { $0 < 3 }.count
            if y == 25 {
                save(a, folder.appending(path: "room_painted.png"))
                save(b, folder.appending(path: "room_real.png"))
            }
        }
        check(
            worst < 0.8 && worst - sum / max(1, n) < 0.1, "the painted room is where the real one is, everywhere alike",
            String(format: "%.2f° off on average, %.2f° at worst", sum / max(1, n), worst))
        check(holes == 0, "no holes around the screens", "\(holes)")
        r.change { $0.room = nil }
    }
    /// A made-up room, all the way round.
    static func wallpaper(_ r: Renderer) -> MTLTexture? {
        let w = Room.width, h = Room.height
        var px = [UInt8](repeating: 255, count: w * h * 4), seed: UInt64 = 7
        func rnd() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 40) / Double(1 << 24)
        }
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4, g = 90 + 60 * sin(Double(x) * 2 * .pi / Double(w) * 3) * cos(Double(y) * 0.004)
                px[i] = UInt8(g * 0.8)
                px[i + 1] = UInt8(g * 0.9)
                px[i + 2] = UInt8(g)
            }
        }
        for _ in 0..<2600 {
            let cx = Int(rnd() * Double(w)), cy = Int(rnd() * Double(h)), a = 12 + Int(rnd() * 130), b = 12 + Int(rnd() * 100),
                c = (UInt8(20 + rnd() * 200), UInt8(20 + rnd() * 200), UInt8(20 + rnd() * 200))
            for y in cy..<min(h, cy + b) {
                for x in cx..<min(w, cx + a) {
                    let i = (y * w + x) * 4
                    px[i] = c.0
                    px[i + 1] = c.1
                    px[i + 2] = c.2
                }
            }
        }
        let x = r.device.makeTexture(
            descriptor: {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
                d.usage = .shaderRead
                return d
            }())
        x?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: px, bytesPerRow: w * 4)
        return x
    }
    /// The whole thing: screens in front of the painted room, while the head moves.
    static func scene(_ w: Workspace, _ r: Renderer, _ folder: URL, _ id: CGDirectDisplayID) async {
        let q = Head.mount(-37.5), eye = Room.Eye(lag: 0, turn: [q.imag.x, q.imag.y, q.imag.z, q.real], learned: true),
            toCam = eye.toView(tilt: -37.5).transpose
        @Sendable func at(_ t: Double) -> simd_double3x3 { HeadView.matrix(yaw: 65 * sin(t * 0.9), pitch: 16 * sin(t * 2.9)) }
        guard let truth = wallpaper(r),
            let room = try? Room(device: r.device, queue: r.queue, eye: eye, past: { (at($0), 0.3, 1) }, travel: { ([], []) })
        else {
            check(false, "room")
            return
        }
        w.use(room)
        w.choices.room = .still
        await wait(0.2)
        check(r.setup.room != nil && room.stage == .starting, "the room starts with the workspace running")
        var t = 0.0
        while room.stage != .done, t < 30 {
            t += 1.0 / 15
            let v = at(t)
            guard let b = shot(r, truth, toCam * v, Look(m: v, neck: true).eye, SIMD2(640 / eye.focal, 360 / eye.focal), 1280, 720, 1)
            else { break }
            room.add(b, at: t)
            while room.painting { try? await Task.sleep(for: .milliseconds(1)) }
            if Int(t * 15) == 60, let s = await photo(id) {
                try? s.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "scene_painting.png"))
            }
        }
        check(room.stage == .done, "painted", String(format: "%.0f s of looking around", t))
        await wait(0.5)
        check(w.roomStage == .done && r.setup.note != nil, "says so in the glasses")
        await wait(4)
        check(r.setup.note == nil, "and the message goes away")
        for (y, p) in [(0.0, 0.0), (18, 6)] {
            pose.withLock { $0 = (y, p, 0) }
            await wait(0.5)
            if let s = await photo(id) {
                try? s.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "scene_\(Int(y)).png"))
            }
        }
        pose.withLock { $0 = (0, 0, 60) }
        await wait(1)
        _ = r.takeStats()
        await wait(6)
        let s = r.takeStats(), n = Double(max(1, s.frames))
        check(
            n / 6 > 112, "smooth with the room on while the head moves",
            String(format: "%.0f a second, %d missed, graphics %.1f ms", n / 6, s.missed, s.gpu / n * 1000))
        w.choices.room = .off
        await wait(0.3)
        check(r.setup.room == nil, "switches off again")
        let was = room.version
        w.choices.room = .still
        await wait(0.3)
        check(r.setup.room != nil && room.stage == .done && room.version == was, "and comes back without the camera")
        w.choices.room = .off
        pose.withLock { $0 = (0, 0, 0) }
    }
    /// A picture of a painted room through any lens. Light changes like a camera's automatic exposure.
    static func shot(
        _ r: Renderer, _ t: MTLTexture, _ cam: simd_double3x3, _ eye: SIMD3<Double>, _ half: SIMD2<Double>, _ w: Int, _ h: Int,
        _ light: Double
    ) -> CVPixelBuffer? {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, w, h, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
        guard let b, let s = CVPixelBufferGetIOSurface(b)?.takeUnretainedValue() else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        guard let o = r.device.makeTexture(descriptor: d, iosurface: s, plane: 0) else { return nil }
        r.photograph(t, into: o, back: cam.transpose, eye: eye, half: SIMD2(half.x, -half.y), light: light)
        return b
    }
    static func save(_ b: CVPixelBuffer, _ u: URL) {
        let c = NSCIImageRep(ciImage: CIImage(cvPixelBuffer: b))
        guard let g = CIContext().createCGImage(c.ciImage, from: c.ciImage.extent) else { return }
        try? NSBitmapImageRep(cgImage: g).representation(using: .png, properties: [:])?.write(to: u)
    }

    /// How much power the whole Mac uses. The battery controller only reports once a minute, so each part takes two reports.
    static func load() -> (sum: Double, n: Double) {
        let e = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { IOObjectRelease(e) }
        let d = IORegistryEntryCreateCFProperty(e, "PowerTelemetryData" as CFString, nil, 0)?.takeRetainedValue() as? NSDictionary
        return (
            (d?["AccumulatedSystemLoad"] as? NSNumber)?.doubleValue ?? 0, (d?["SystemLoadAccumulatorCount"] as? NSNumber)?.doubleValue ?? 0
        )
    }
    static func report() async {
        let n = load().n
        let t = CACurrentMediaTime()
        while load().n == n, CACurrentMediaTime() - t < 75 { await wait(0.5) }
    }
    static func power(_ r: Renderer, _ pages: [NSWindow]) async {
        for part in ["reading, head nearly still", "video on one screen, head nearly still"] {
            if part.hasPrefix("video") { (pages[1].contentView as? Page)?.animate() }
            pose.withLock { $0 = (0, 0, -1) }
            await report()
            let a = load(), c = cpu(), t = CACurrentMediaTime()
            _ = r.takeStats()
            await report()
            let b = load(), s = r.takeStats(), d = CACurrentMediaTime() - t
            print(
                String(
                    format:
                        "power, %@: %.2f W for the whole Mac, %.0f pictures drawn a second, processor %.0f%%, graphics %.1f ms a picture",
                    part, (b.sum - a.sum) / max(1, b.n - a.n) / 1000, Double(s.frames) / d, (cpu() - c) / d * 100,
                    s.gpu / Double(max(1, s.frames)) * 1000))
        }
    }
    /// A small window on a real display: do pictures appear when the drawing expects them to?
    static func timing() async {
        guard let s = NSScreen.main, let r = try? Renderer(head: { _ in matrix_identity_double3x3 }) else { return }
        let w = NSWindow(
            contentRect: CGRect(x: s.frame.maxX - 340, y: s.frame.minY + 60, width: 320, height: 180), styleMask: .borderless,
            backing: .buffered, defer: false)
        w.level = .floating
        w.ignoresMouseEvents = true
        let v = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        r.attach(to: v)
        w.contentView = v
        w.orderFrontRegardless()
        r.period = 1 / 60
        r.start(size: CGSize(width: 640, height: 360), hz: s.maximumFramesPerSecond, view: v)
        for _ in 0..<40 {
            await wait(0.1)
            r.keepAlive()
        }
        _ = r.takeStats()
        await wait(8)
        let a = r.takeStats()
        r.stop()
        w.orderOut(nil)
        print(String(format: "real display: %d drawn, %d missed, %d repeated, %d handed over late", a.frames, a.missed, a.repeated, a.slow))
    }
    /// Upright screens: does the Mac's own layout hold together in every mix, and do the screens clear each other in view?
    static func upright() {
        var bad: [String] = []
        for n in 1...3 {
            for points in [1280.0, 1440, 1600, 1920] {
                for mask in 0..<(1 << n) {
                    let columns = Screens.columns(n), tall = Set(columns.enumerated().filter { mask >> $0.offset & 1 == 1 }.map(\.element))
                    let usual = Workspace.usual(n, width: 48, tall: tall)
                    var ways = [usual]
                    if n > 1 {
                        var above = usual
                        above[n - 1] = Spot(yaw: 1, pitch: 40)
                        ways.append(above)
                    }
                    for spots in ways {
                        let named = zip(columns, spots).map { (column: $0, spot: $1, span: Workspace.span(48, tall: tall.contains($0))) }
                        let plan = Screens.Plan(
                            columns: columns, points: CGSize(width: points, height: points * 9 / 16), tall: tall,
                            cells: Screens.cells(named))
                        let laptop = CGSize(width: 1470, height: 956), all = plan.frames, main = all[0]!
                        let own = CGRect(origin: plan.below(laptop, under: main.maxY), size: laptop), f = Array(all.values) + [own]
                        let apart = !f.indices.contains { i in f.indices.contains { $0 > i && f[i].intersects(f[$0]) } }
                        let touching = f.allSatisfy { a in
                            f.contains {
                                $0 != a && $0.insetBy(dx: -1, dy: 0).intersects(a) || $0 != a && $0.insetBy(dx: 0, dy: -1).intersects(a)
                            }
                        }
                        let whole = f.allSatisfy { $0 == $0.integral }
                        // The pointer can't get from any of our screens onto a hidden one.
                        let away = [
                            CGRect(origin: plan.corner(dark: laptop), size: laptop),
                            CGRect(
                                origin: plan.corner(glasses: CGSize(width: 1920, height: 1080)), size: CGSize(width: 1920, height: 1080)),
                        ]
                        for h in away {
                            for f in all.values {
                                let x = min(h.maxX, f.maxX) - max(h.minX, f.minX), y = min(h.maxY, f.maxY) - max(h.minY, f.minY)
                                if x > 0 && y >= 0 || y > 0 && x >= 0 { bad.append("pointer slips \(h) \(f)") }
                            }
                            if !all.values.contains(where: { f in
                                (h.maxX == f.minX || h.minX == f.maxX) && (h.maxY == f.minY || h.minY == f.maxY)
                            }) {
                                bad.append("hidden screen floats \(h)")
                            }
                        }
                        if away[0].intersects(away[1]) { bad.append("hidden screens overlap") }
                        if !apart || !touching || !whole || main.origin != .zero || all.count != n {
                            bad.append("\(n) \(points) \(tall) \(f)")
                        }
                    }
                    let seen = zip(columns, usual).map {
                        (Place(yaw: $1.yaw, pitch: $1.pitch), Workspace.size(48, tall: tall.contains($0)))
                    }
                    if seen.indices.contains(where: { i in
                        seen.indices.contains { $0 > i && Layout.overlaps(seen[i].0, seen[i].1, seen[$0].0, seen[$0].1, gap: 1) }
                    }) {
                        bad.append("view \(n) \(tall)")
                    }
                }
            }
        }
        check(bad.isEmpty, "upright screens fit together in every mix", bad.first ?? "")
    }
    /// Settings from an early build, where the viewing angle had been raised to fit a whole screen in view.
    static func upgrading() {
        var o = Choices()
        o.version = 2
        o.diagonal = 64
        o.width = 53.754
        o.zoom = 2.5
        o.spots = ["2": [Spot(), Spot(yaw: 62.7)]]
        let n = o.updated(), glasses = CGSize(width: 1920, height: 1080)
        func dots(_ c: Choices) -> Double { 2 * Lens(size: glasses, diagonal: c.diagonal).focal * tan(c.width * .pi / 360) }
        check(
            n.diagonal == 57 && abs(dots(n) - dots(o)) < 1 && n.zoom == 2 && n.updated() == n && n.spots["2"]![1].yaw < 56,
            "a raised viewing angle becomes a smaller size that looks the same",
            String(format: "%.1f° wide, %.0f dots, before %.0f", n.width, dots(n), dots(o)))
        var z = n
        z.zoom = 1.5
        for _ in 0..<9 { z.zoom = z.zoom(1) }
        check(z.zoom == 5 && z.zoom(-1) == 4, "reading size steps stay in range")
    }
    /// Held still while reading, on time while turning, and never a jump.
    static func steadying() {
        func run(_ head: (Double) -> simd_double3x3) -> (still: Double, behind: Double, jump: Double) {
            let h = Steady()
            var last = head(0), before = head(0), still = 0, behind = 0.0, jump = 0.0
            for i in 0..<2400 {
                let t = Double(i) / 120, v = head(t), s = h.hold(v, at: t, slack: Steady.slack)
                if i > 60 {
                    let moved = Steady.angle(s * last.transpose)
                    if moved < 0.0005 { still += 1 }
                    behind = max(behind, Steady.angle(v * s.transpose))
                    jump = max(jump, moved - Steady.angle(v * before.transpose))
                }
                last = s
                before = v
            }
            return (Double(still) / 2339, behind, jump)
        }
        let rest = run { HeadView.matrix(yaw: 0.05 * sin($0) + 0.006 * sin($0 * 50), pitch: 0.04 * sin($0 * 0.8)) }
        let read = run(sway), turn = run { HeadView.matrix(yaw: 25 * $0, pitch: 3) },
            mixed = run { HeadView.matrix(yaw: 12 * sin($0), pitch: 0) }
        check(rest.still > 0.95, "letters stand still when the head rests", String(format: "%.0f%% of the time", rest.still * 100))
        check(read.behind < Steady.slack + 0.01, "never far behind while reading", String(format: "%.2f° at most", read.behind))
        check(turn.behind < 0.01, "exactly on time in a turn", String(format: "%.3f°", turn.behind))
        check(max(read.jump, mixed.jump) < 0.03, "no jumps when it lets go", String(format: "%.3f° at most", max(read.jump, mixed.jump)))
    }
    /// Pictures of every tab of the settings window, drawn by the window itself, so nothing else on the Mac is in them.
    static func window(_ folder: URL) async {
        let w = Workspace(head: { _ in nil })
        w.choices = Choices()
        for (n, tab) in ["Screens", "Reading", "Room", "Fit", "Keys"].enumerated() {
            let host = NSHostingView(rootView: Controls(w: w, tab: tab))
            let box = NSWindow(
                contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
            box.isReleasedWhenClosed = false
            box.appearance = NSAppearance(named: n % 2 == 0 ? .aqua : .darkAqua)
            box.contentView = host
            box.setFrameOrigin(CGPoint(x: -20000, y: -20000))
            box.orderBack(nil)
            await wait(0.6)
            guard let b = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: b)
            check(b.pixelsWide > 400 && host.fittingSize.height < 860, "settings window, \(tab)", "\(host.fittingSize)")
            try? b.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "window-\(tab).png"))
            box.orderOut(nil)
        }
    }
    /// The longest the app's own window couldn't answer.
    final class Stuck: @unchecked Sendable {
        private let worst = OSAllocatedUnfairLock(initialState: 0.0), over = OSAllocatedUnfairLock(initialState: false)
        init() {
            Thread { [self] in
                while !over.withLock({ $0 }) {
                    let asked = CACurrentMediaTime(), done = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { done.signal() }
                    done.wait()
                    worst.withLock { $0 = max($0, CACurrentMediaTime() - asked) }
                    Thread.sleep(forTimeInterval: 0.004)
                }
            }.start()
        }
        func stop() -> Double {
            over.withLock { $0 = true }
            return worst.withLock { $0 }
        }
    }
    /// Turning screens upright and back while the workspace runs.
    static func stand(_ w: Workspace, _ r: Renderer) async {
        for (column, up) in [(0, true), (1, true), (0, false), (1, false)] {
            _ = r.takeStats()
            let stuck = Stuck(), t = CACurrentMediaTime(), i = column + 1,
                want = up ? CGSize(width: 900, height: 1600) : CGSize(width: 1600, height: 900)
            w.stand(column, up)
            while r.setup.panes[safe: i]?.bounds.size != want, CACurrentMediaTime() - t < 9 { await wait(0.02) }
            let took = CACurrentMediaTime() - t
            await wait(0.6)
            let p = r.setup.panes, id = p[i].capture.display, image = p[i].capture.frame.image
            let dots = image.map { CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0)) }
            check(
                w.phase == .on && p.count == 3 && p[1].bounds.origin == .zero && CGDisplayBounds(id).size == want
                    && CGDisplayCopyDisplayMode(id)?.pixelWidth == Int(want.width) * 2 && dots == want.doubled
                    && p.allSatisfy { $0.bounds == CGDisplayBounds($0.capture.display) },
                "turns a screen \(up ? "upright" : "back")",
                String(
                    format: "%.1f s, picture held for %.0f ms at most, own window stuck for %.2f s", took, r.takeStats().worst * 1000,
                    stuck.stop()))
        }
        // Stopping in the middle of a change.
        w.choices.screens = 2
        w.choices.tall = []
        await wait(0.3)
        w.choices.screens = 3
        await wait(0.6)
        await w.close(byHand: true)
        await wait(4)
        check(
            w.phase == .off && w.problem == nil && Screens.online().count == 2, "stops cleanly in the middle of a change", w.problem ?? "")
    }
    /// Just the Mac's extra screens, with nothing drawn: every kind of change, twice over.
    static func only(_ glasses: CGDirectDisplayID) async {
        let s = Screens()
        bare = s
        for round in 1...2 {
            for (n, points, tall) in [
                (3, 1600.0, Set<Int>()), (2, 1600, []), (3, 1600, []), (3, 1440, []), (3, 1440, [1]), (3, 1440, [-1, 0, 1]), (1, 1440, [0]),
                (3, 1440, []), (1, 1600, []), (3, 1600, [1]),
            ] {
                let plan = Screens.Plan(columns: Screens.columns(n), points: CGSize(width: points, height: points * 9 / 16), tall: tall)
                let t = CACurrentMediaTime()
                guard !stopping else { return }
                try? await s.open(plan, glasses: glasses)
                let took = CACurrentMediaTime() - t
                await wait(0.5)
                let right =
                    s.slots.map(\.column) == plan.columns
                    && s.slots.allSatisfy {
                        CGDisplayBounds($0.id) == plan.frames[$0.column]
                            && (NSScreen.screens.first { [id = $0.id] in Workspace.id($0) == id }?.backingScaleFactor == 2)
                    }
                check(
                    right && took < 4, "round \(round): \(n) screens, text \(Int(points)), upright \(tall.sorted())",
                    String(format: "%.1f s", took))
            }
        }
        await s.close()
    }
    static func count(_ w: Workspace, _ r: Renderer) async {
        for n in [1, 2, 3, 2, 3, 1, 3] {
            _ = r.takeStats()
            let stuck = Stuck(), t = CACurrentMediaTime()
            w.choices.screens = n
            while r.setup.panes.count != n, CACurrentMediaTime() - t < 9 { await wait(0.02) }
            let d = CACurrentMediaTime() - t
            await wait(0.5)
            check(
                w.phase == .on && r.setup.panes.count == n
                    && r.setup.panes.map(\.bounds)
                        == Screens.columns(n).map { CGRect(x: Double($0) * 1600, y: 0, width: 1600, height: 900) }
                    && r.setup.panes.allSatisfy { $0.bounds == CGDisplayBounds($0.capture.display) },
                "changes to \(n) screens without stopping",
                String(
                    format: "%.1f s, picture held for %.0f ms at most, own window stuck for %.2f s", d, r.takeStats().worst * 1000,
                    stuck.stop()))
        }
    }
    static func cpu() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
    static var eye: Capture?
    static func photo(_ id: CGDirectDisplayID) async -> NSBitmapImageRep? {
        guard let i = eye?.frame.image else { return nil }
        CVPixelBufferLockBaseAddress(i, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(i, .readOnly) }
        let w = CVPixelBufferGetWidth(i), h = CVPixelBufferGetHeight(i), row = CVPixelBufferGetBytesPerRow(i),
            p = CVPixelBufferGetBaseAddress(i)!.assumingMemoryBound(to: UInt8.self)
        guard
            let b = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32), let o = b.bitmapData
        else { return nil }
        for y in 0..<h {
            for x in 0..<w {
                let q = p + y * row + x * 4, r = o + (y * w + x) * 4
                r[0] = q[2]
                r[1] = q[1]
                r[2] = q[0]
                r[3] = 255
            }
        }
        return b
    }
    /// Follows the green mark in every picture the glasses get while the head swings, and works out how late the screens are against the head.
    static func swing(_ id: CGDirectDisplayID, _ r: Renderer) async {
        let from = eye!.frame.number
        var seen: [(t: Double, x: Double)] = [], last = -1, begin = CACurrentMediaTime()
        while CACurrentMediaTime() - begin < 6 {
            let f = eye!.frame
            if f.number != last, let i = f.image {
                last = f.number
                if let x = green(i) { seen.append((f.taken, x)) }
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        let l = Lens(size: CGSize(width: 1920, height: 1080), diagonal: 57), p = r.setup.panes[1]
        func expected(_ t: Double) -> Double {
            let m = l.mapping(p.place, p.size, look: Look(m: HeadView.matrix(yaw: 10 * sin(t * 3), pitch: 0), neck: true))!
            return Lens.apply(m, CGPoint(x: p.size.width / 2, y: p.size.height / 2)).x
        }
        var best = (0.0, 1e9)
        for ms in stride(from: -80.0, through: 80, by: 1) {
            let e = sqrt(seen.map { pow($0.x - expected($0.t + ms / 1000), 2) }.reduce(0, +) / Double(max(1, seen.count)))
            if e < best.1 { best = (ms, e) }
        }
        let gaps = zip(seen, seen.dropFirst()).map { $1.t - $0.t }
        check(
            seen.count > 200, "the picture in the glasses keeps moving",
            "\(seen.count) checked of \(eye!.frame.number - from) in 6 s, longest gap \(Int((gaps.max() ?? 9) * 1000)) ms")
        check(
            best.1 < 5, "every picture fits the head's movement",
            String(format: "%.1f px off on average, drawn for %.0f ms after it is on the wire", best.1, best.0))
    }
    static func green(_ i: CVPixelBuffer) -> Double? {
        CVPixelBufferLockBaseAddress(i, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(i, .readOnly) }
        let q = CVPixelBufferGetBaseAddress(i)!.assumingMemoryBound(to: UInt8.self) + 540 * CVPixelBufferGetBytesPerRow(i)
        var s = 0.0, n = 0.0
        for x in 0..<1920 where q[x * 4 + 1] > 180 && q[x * 4] < 90 && q[x * 4 + 2] < 90 {
            s += Double(x) + 0.5
            n += 1
        }
        return n > 20 ? s / n : nil
    }
    /// Middle of the coloured mark.
    static func find(_ b: NSBitmapImageRep, _ i: Int) -> CGPoint? {
        var x = 0.0, y = 0.0, n = 0.0
        for v in 200..<900 {
            for u in 300..<1650 {
                var p = [Int](repeating: 0, count: 5)
                b.getPixel(&p, atX: u, y: v)
                let c = Array(p[0..<3])
                if c[i] > 170, c[(i + 1) % 3] < 110, c[(i + 2) % 3] < 110 {
                    x += Double(u) + 0.5
                    y += Double(v) + 0.5
                    n += 1
                }
            }
        }
        return n > 50 ? CGPoint(x: x / n, y: y / n) : nil
    }
    static func contrast(_ b: NSBitmapImageRep, _ row: Int) -> Double {
        let y = 540 + 100 + row * 60
        var v: [Int] = []
        for x in 860..<1060 {
            var p = [Int](repeating: 0, count: 5)
            b.getPixel(&p, atX: x, y: y)
            v.append(p[1])
        }
        v.sort()
        return Double(v[180] - v[20]) / 255
    }
}
final class Page: NSView {
    let mark: NSColor
    var drawn = 0
    private var t = 0.0, timer: Timer?
    init(_ c: NSColor) {
        mark = c
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    func stop() {
        timer?.invalidate()
        timer = nil
    }
    func animate() {
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.t += 6
                self?.needsDisplay = true
            }
        }
    }
    override func draw(_ r: NSRect) {
        drawn += 1
        NSColor.white.setFill()
        bounds.fill()
        let s = "The quick brown fox jumps over the lazy dog. 0123456789 func body(content: Content) -> some View { }"
        for (i, size) in [11.0, 12, 13, 15, 18].enumerated() {
            ("\(Int(size)) pt  " + s as NSString).draw(
                at: CGPoint(x: 60, y: bounds.height - 90 - Double(i) * 34),
                withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black])
        }
        NSColor.black.setFill()
        for (row, n) in [4.0, 3, 2].enumerated() {
            let y = 450 - (100 + Double(row) * 60) / 0.973 - 20, w = n / 2
            var x = 640.0
            while x < 960 {
                CGRect(x: x, y: y, width: w, height: 40).fill()
                x += 2 * w
            }
        }
        if timer != nil {
            NSColor.systemPurple.setFill()
            CGRect(x: t.truncatingRemainder(dividingBy: 1500), y: 60, width: 100, height: 100).fill()
        }
        mark.setFill()
        NSBezierPath(ovalIn: CGRect(x: 780, y: 430, width: 40, height: 40)).fill()
    }
}
