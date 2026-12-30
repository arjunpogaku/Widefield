import AppKit

/// The extra Mac screens, and where every screen sits. Everything here is "for this app only":
/// if the app quits or crashes, macOS removes the screens and puts the old layout back by itself.
///
/// macOS announces every change to every open app, one after another, and the whole Mac waits. So this changes as little as
/// possible, all at once, and never from the app's main thread.
final class Screens: @unchecked Sendable {
    static let sizes: [(name: String, width: Double)] = [("Small", 1920), ("Normal", 1600), ("Large", 1440), ("Largest", 1280)]

    /// What the screens should be like. Column 0 is the main screen, with the menu bar and the Dock. -1 is left of it, 1 is right.
    struct Plan: Equatable {
        var columns = [0]
        /// How much fits on one screen lying down. Fewer points make everything on it bigger.
        var points = CGSize(width: 1600, height: 900)
        /// The columns that stand upright, like a page.
        var tall = Set<Int>()
        /// Which way each screen lies from the main one, in steps, so the pointer crosses where the screens touch in your view.
        var cells = [Int: Cell]()
        /// The laptop's own screen is dark, so the pointer must not wander onto it.
        var dark = false

        func size(_ column: Int) -> CGSize { tall.contains(column) ? CGSize(width: points.height, height: points.width) : points }

        /// Where every screen goes in the Mac's own layout. The main one is at zero, and the others touch it with their middles level.
        var frames: [Int: CGRect] {
            var o = [0: CGRect(origin: .zero, size: size(0))]
            let at = { (c: Int) in cells[c] ?? Cell(x: c, y: 0) }
            for c in columns.filter({ $0 != 0 }).sorted(by: { at($0).steps < at($1).steps }) {
                let cell = at(c), z = size(c), row = o.filter { $0.key == 0 || at($0.key).isBetween(cell) }.values
                let main = o[0]!
                var f = CGRect(
                    x: ((main.width - z.width) / 2).rounded(), y: ((main.height - z.height) / 2).rounded(), width: z.width, height: z.height
                )
                if cell.x > 0 { f.origin.x = row.map(\.maxX).max()! }
                if cell.x < 0 { f.origin.x = row.map(\.minX).min()! - z.width }
                if cell.y > 0 { f.origin.y = row.map(\.maxY).max()! }
                if cell.y < 0 { f.origin.y = row.map(\.minY).min()! - z.height }
                o[c] = f
            }
            return o
        }

        /// Screens you can't see touch yours only at a corner, where the pointer can't slip in. The dark laptop goes at the bottom left.
        /// It used to sit right under the main screen: going down for the Dock, the pointer fell onto it and never stopped at the edge.
        func corner(dark size: CGSize) -> CGPoint {
            let all = frames.values, x = all.map(\.minX).min()!
            return CGPoint(x: x - size.width, y: all.filter { $0.minX == x }.map(\.maxY).max()!)
        }
        /// And the glasses' own screen, which is hidden behind the workspace, at the top right.
        func corner(glasses size: CGSize) -> CGPoint {
            let all = frames.values, x = all.map(\.maxX).max()!
            return CGPoint(x: x, y: all.filter { $0.maxX == x }.map(\.minY).min()! - size.height)
        }
        /// The Mac's other screens go under the main one, as they sit on the desk, and never on top of one of ours.
        func below(_ size: CGSize, under y: CGFloat) -> CGPoint {
            let all = frames.values, right = frames[0]!.maxX - size.width
            for x in [0, right] {
                let f = CGRect(origin: CGPoint(x: x, y: y), size: size)
                if !all.contains(where: { $0.intersects(f) }) { return f.origin }
            }
            return CGPoint(x: 0, y: max(y, all.map(\.maxY).max()!))
        }
    }
    struct Cell: Equatable {
        var x: Int, y: Int
        var steps: Int { abs(x) + abs(y) }
        /// On the same side of the main screen as `other`, and nearer to it.
        func isBetween(_ other: Cell) -> Bool { x.signum() == other.x.signum() && y.signum() == other.y.signum() && steps < other.steps }
    }
    /// Turns the arrangement in your view into steps. `spans` is how big each screen looks, in degrees.
    static func cells(_ spots: [(column: Int, spot: Spot, span: CGSize)]) -> [Int: Cell] {
        var o = [0: Cell(x: 0, y: 0)]
        guard let main = spots.first(where: { $0.column == 0 })?.span else { return o }
        for (c, s, z) in spots.sorted(by: { hypot($0.spot.yaw, $0.spot.pitch) < hypot($1.spot.yaw, $1.spot.pitch) }) where c != 0 {
            let beside = abs(s.yaw) / (main.width + z.width) >= abs(s.pitch) / (main.height + z.height)
            let step = beside ? Cell(x: s.yaw < 0 ? -1 : 1, y: 0) : Cell(x: 0, y: s.pitch > 0 ? -1 : 1)
            var at = step
            while o.values.contains(at) { at = Cell(x: at.x + step.x, y: at.y + step.y) }
            o[c] = at
        }
        return o
    }

    struct Slot {
        let column: Int, display: CGVirtualDisplay
        var id: CGDirectDisplayID { display.displayID }
    }
    private(set) var slots: [Slot] = []
    private(set) var plan = Plan()
    private let queue = DispatchQueue(label: "screens", qos: .userInitiated)
    static func columns(_ n: Int) -> [Int] { n == 1 ? [0] : n == 2 ? [0, 1] : [-1, 0, 1] }
    private static func name(_ c: Int) -> String { c == 0 ? "Widefield Main" : c < 0 ? "Widefield Left" : "Widefield Right" }

    static func online() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }
    /// `room` is the most dots the screen may ever have each way, so it can change size and stand upright later.
    static func make(_ name: String, serial: UInt32, size: CGSize, hz: Double, sharp: Bool, room: UInt32? = nil) -> CGVirtualDisplay? {
        let d = CGVirtualDisplayDescriptor(), k: UInt32 = sharp ? 2 : 1
        d.name = name
        d.vendorID = 0x5857
        d.productID = 7
        d.serialNum = serial
        d.maxPixelsWide = room ?? UInt32(size.width) * k
        d.maxPixelsHigh = room ?? UInt32(size.height) * k
        d.sizeInMillimeters = CGSize(width: 600, height: 600 * size.height / size.width)
        d.queue = DispatchQueue.global(qos: .userInitiated)
        guard let v = CGVirtualDisplay(descriptor: d) else { return nil }
        return shape(v, size: size, hz: hz, sharp: sharp) ? v : nil
    }
    @discardableResult private static func shape(_ v: CGVirtualDisplay, size: CGSize, hz: Double, sharp: Bool) -> Bool {
        let s = CGVirtualDisplaySettings()
        s.hiDPI = sharp ? 1 : 0
        s.modes = [CGVirtualDisplayMode(width: UInt32(size.width), height: UInt32(size.height), refreshRate: hz)]
        return v.apply(s)
    }
    private func run<T>(_ f: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result(catching: f)) } }
    }

    /// Changes the screens to match `new`. Resizing, turning and removing screens happens in place, in a moment.
    /// Adding one makes them all afresh, in one go: when a screen joins others, macOS mirrors the laptop onto one of them for a moment,
    /// and that one no longer listens to requests for its size. Seen again and again on macOS 27.2 and 27.3.
    func open(_ new: Plan, glasses: CGDirectDisplayID) async throws {
        try await run { [self] in
            // While screens are made, the glasses copy the laptop for a moment and seem to have its size.
            if !Self.copying(glasses) { glassesSize = CGDisplayBounds(glasses).size }
            defer { tuck(glasses) }
            let old = plan
            plan = new
            if !slots.isEmpty, slots.map(\.column) == new.columns, settled() { return }
            if !slots.isEmpty, new.columns.allSatisfy({ c in slots.contains { $0.column == c } }) {
                slots.removeAll { !new.columns.contains($0.column) }
                for s in slots where old.size(s.column) != new.size(s.column) {
                    Self.shape(s.display, size: new.size(s.column), hz: 60, sharp: true)
                }
                if try arrange(glasses: glasses, tries: 2) { return }
                Diary.note("made the screens afresh: \(describe())")
            }
            for _ in 0..<2 {
                if !slots.isEmpty {
                    slots = []
                    Thread.sleep(forTimeInterval: 0.3)
                }
                try fill()
                if try arrange(glasses: glasses, tries: 3) { return }
                Diary.note("screens not quite as planned: \(describe())")
            }
            // Slightly wrong places are better than no workspace. Only give up if a screen is really missing.
            guard Set(slots.map(\.id)).isSubset(of: Set(Self.online())) else { throw Problem("macOS didn't accept the screen layout.") }
        }
    }
    private func fill() throws {
        for c in plan.columns {
            guard let v = Self.make(Self.name(c), serial: UInt32(20 + c), size: plan.size(c), hz: 60, sharp: true, room: 3840) else {
                throw Problem("macOS refused to make the extra screens.")
            }
            slots.append(Slot(column: c, display: v))
        }
        wait(4) { Set(self.slots.map(\.id)).isSubset(of: Set(Self.online())) }
        Thread.sleep(forTimeInterval: 0.3)  // macOS arranges things its own way first
    }
    private func arrange(glasses: CGDirectDisplayID, tries: Int) throws -> Bool {
        for _ in 0..<tries {
            if settled() { return true }
            sharpen()
            try arrange(glasses: glasses)
            wait(1) { self.settled() }
        }
        return settled()
    }
    /// A new screen comes up twice as big and not sharp. Choosing the sharp mode works when nothing else is asked for in the same request:
    /// together with moving the screens, macOS sometimes quietly drops it. Measured on macOS 27.3.
    private func sharpen() {
        let wrong = slots.filter { !sized($0) }
        guard !wrong.isEmpty else { return }
        let every = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { return }
        for s in wrong {
            let z = plan.size(s.column)
            if let m = (CGDisplayCopyAllDisplayModes(s.id, every) as? [CGDisplayMode])?.first(where: {
                $0.width == Int(z.width) && $0.height == Int(z.height) && $0.pixelWidth == Int(z.width) * 2
            }) {
                CGConfigureDisplayWithDisplayMode(c, s.id, m, nil)
            }
        }
        CGCompleteDisplayConfiguration(c, .forAppOnly)
        wait(1) { wrong.allSatisfy(self.sized) }
    }
    private func wait(_ s: Double, until ok: () -> Bool) {
        let end = CFAbsoluteTimeGetCurrent() + s
        while !ok(), CFAbsoluteTimeGetCurrent() < end { Thread.sleep(forTimeInterval: 0.05) }
    }
    private func sized(_ s: Slot) -> Bool {
        let want = plan.size(s.column), m = CGDisplayCopyDisplayMode(s.id)
        return CGDisplayBounds(s.id).size == want && (m == nil || m!.pixelWidth == Int(want.width) * 2)  // sometimes macOS has no answer here although all is well
    }
    private func settled() -> Bool {
        let frames = plan.frames
        return slots.allSatisfy { sized($0) && CGDisplayBounds($0.id) == frames[$0.column] }
            && Self.online().allSatisfy { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
    }
    private func arrange(glasses: CGDirectDisplayID) throws {
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { throw Problem("The screens are busy. Try again.") }
        let all = Self.online(), frames = plan.frames, mine = slots.map(\.id)
        for d in all where CGDisplayMirrorsDisplay(d) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(c, d, kCGNullDirectDisplay)
        }
        for s in slots {
            let f = frames[s.column]!
            CGConfigureDisplayOrigin(c, s.id, Int32(f.minX), Int32(f.minY))
        }
        let hidden = tucked(glasses)
        for (d, at) in hidden { CGConfigureDisplayOrigin(c, d, Int32(at.x), Int32(at.y)) }
        var y = slots.compactMap { s in frames[s.column].flatMap { $0.midX == frames[0]!.midX ? $0.maxY : nil } }.max() ?? 0
        for d in all where !mine.contains(d) && hidden[d] == nil {
            let z = CGDisplayBounds(d).size, at = plan.below(z, under: y)
            CGConfigureDisplayOrigin(c, d, Int32(at.x), Int32(at.y))
            y = at.y + z.height
        }
        guard CGCompleteDisplayConfiguration(c, .forAppOnly) == .success else { throw Problem("macOS didn't accept the screen layout.") }
    }
    private var glassesSize = CGSize(width: 1920, height: 1080)
    /// Where the screens go that you can't see.
    private func tucked(_ glasses: CGDirectDisplayID) -> [CGDirectDisplayID: CGPoint] {
        var o = [glasses: plan.corner(glasses: glassesSize)]
        if plan.dark, let d = Self.online().first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            o[d] = plan.corner(dark: CGDisplayBounds(d).size)
        }
        return o
    }
    /// Checks the hidden screens once, after everything else is in place, and moves them if they aren't out of the pointer's way.
    private func tuck(_ glasses: CGDirectDisplayID) {
        func wrong() -> [CGDirectDisplayID] { tucked(glasses).filter { CGDisplayBounds($0.key).origin != $0.value }.map(\.key) }
        guard !slots.isEmpty, settled(), !wrong().isEmpty else { return }
        try? arrange(glasses: glasses)
        wait(1) { wrong().isEmpty }
        if !wrong().isEmpty {
            Diary.note(
                "hidden screens not quite as planned: "
                    + wrong().map { d in
                        let b = CGDisplayBounds(d)
                        return "\(d == glasses ? "glasses" : "laptop") \(Int(b.width))x\(Int(b.height)) at \(Int(b.minX)),\(Int(b.minY))"
                    }.joined(separator: "; "))
        }
    }
    /// A display that is copying another one, or being copied, isn't a screen of its own, and apps can't draw on it.
    static func copying(_ d: CGDirectDisplayID) -> Bool { CGDisplayIsInMirrorSet(d) != 0 }
    private func describe() -> String {
        slots.map { s in
            let b = CGDisplayBounds(s.id)
            return "\(Self.name(s.column)) \(Int(b.width))x\(Int(b.height)) at \(Int(b.minX)),\(Int(b.minY))"
        }.joined(separator: "; ")
    }
    func close() async {
        try? await run { [self] in
            guard !slots.isEmpty else { return }
            slots = []
            CGRestorePermanentDisplayConfiguration()
        }
    }
}
struct Problem: LocalizedError {
    let text: String
    init(_ t: String) { text = t }
    var errorDescription: String? { text }
}

/// A plain text log that can be read afterwards. No window names, no pictures, nothing you type.
enum Diary {
    /// Tests keep their own log, so they never mix with how the app really ran.
    static let file: URL = {
        let testing = CommandLine.arguments.contains("--test"), files = FileManager.default
        let home = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], d = home.appending(path: "Widefield")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appending(path: testing ? "test-log.txt" : "log.txt")
    }()
    private static let queue = DispatchQueue(label: "diary")
    private static let biggest = 1_000_000
    static func note(_ s: String) {
        let time = Date().formatted(
            .iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.colon)
                .timeZone(separator: .omitted))
        let line = Data("\(time)  \(s)\n".utf8)
        queue.async {
            guard let h = try? FileHandle(forWritingTo: file) else {
                try? line.write(to: file)
                return
            }
            let size = (try? h.seekToEnd()) ?? 0
            try? h.write(contentsOf: line)
            try? h.close()
            // Start a new file now and then, and keep the one before it.
            if size > biggest {
                let old = file.deletingPathExtension().appendingPathExtension("old.txt")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: file, to: old)
            }
        }
    }
}
