import SwiftUI

/// The settings window.
struct Controls: View {
    @ObservedObject var w: Workspace
    @State var tab = "Screens"
    var body: some View {
        VStack(spacing: 0) {
            header.padding(20)
            TabView(selection: $tab) {
                Tab("Screens", systemImage: "rectangle.split.3x1", value: "Screens") { screens }
                Tab("Reading", systemImage: "text.magnifyingglass", value: "Reading") { reading }
                Tab("Room", systemImage: "sofa", value: "Room") { room }
                Tab("Fit", systemImage: "eyeglasses", value: "Fit") { fit }
                Tab("Keys", systemImage: "keyboard", value: "Keys") { keys }
            }.frame(height: 450)
        }.frame(width: 500)
    }

    // MARK: Top of the window

    private var ready: Bool { w.glassesHere && w.tracking && w.canSee }
    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(About.name).font(.title2.weight(.semibold))
                    Text(summary).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    w.phase == .off ? w.start() : w.stop()
                } label: {
                    Text(w.phase == .off ? "Start" : w.phase == .starting ? "Starting…" : w.phase == .stopping ? "Stopping…" : "Stop")
                        .frame(minWidth: 76)
                }
                .controlSize(.large).buttonStyle(.borderedProminent)
                .disabled(w.phase == .starting || w.phase == .stopping || (w.phase == .off && !w.glassesHere))
            }
            if !ready { setup }
            if w.lowPower {
                Label("Low Power Mode is on, so films and scrolling update about 30 times a second.", systemImage: "battery.25percent")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let p = w.problem {
                Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private var summary: String {
        switch w.phase {
        case .starting: return "Setting up your screens"
        case .stopping: return "Putting your own screens back"
        case .on: return w.choices.screens == 1 ? "1 screen in your glasses" : "\(w.choices.screens) screens in your glasses"
        case .off: return w.glassesHere ? "Ready to start" : "Plug in your glasses to begin"
        }
    }
    /// What is still missing. Gone once everything works.
    private var setup: some View {
        VStack(alignment: .leading, spacing: 8) {
            step(w.canSee, "Screen Recording", "Lets Widefield show your screens in the glasses.", "Privacy_ScreenCapture")
            step(w.glassesHere, "Glasses", w.glassesHere ? "Plugged in." : "Plug them in, set to Follow with Stabilizer off.", nil)
            step(
                w.tracking, "Head tracking",
                w.blocked
                    ? "Allow Local Network, then replug the glasses."
                    : w.detour
                        ? "A VPN is in the way. Turn it off, replug the glasses, then turn it on again."
                        : w.glassesHere
                            ? "Connecting. If this stays, allow Local Network or replug the glasses."
                            : "Starts when the glasses are plugged in.",
                w.blocked ? "Privacy_LocalNetwork" : nil)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
    private func step(_ done: Bool, _ title: String, _ text: String, _ pane: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(done ? .green : .secondary)
                .accessibilityLabel(done ? "Done" : "Not done")
            Text(title).fontWeight(.medium)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !done, let pane {
                Button("Allow…") {
                    if pane == "Privacy_ScreenCapture" { CGRequestScreenCaptureAccess() }
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                }
            }
        }
    }

    // MARK: Tabs

    /// The widest a screen can be and still show all of itself, with a little room to spare.
    static let fits = 48.0
    private var screens: some View {
        Form {
            Section {
                Picker("Screens", selection: $w.choices.screens) { ForEach(1...3, id: \.self) { Text("\($0)").tag($0) } }
                    .pickerStyle(.segmented)
                ForEach(Screens.columns(w.choices.screens), id: \.self) { c in
                    Toggle(
                        c == 0 ? "Main screen upright" : c < 0 ? "Left screen upright" : "Right screen upright",
                        isOn: Binding(get: { w.isUpright(c) }, set: { w.stand(c, $0) }))
                }
                hint("An upright screen is like a page, good for papers. ⌃⌥O turns the screen you're looking at.")
            }
            Section {
                slider("Size", $w.choices.width, 28...60, "\(Int(w.choices.width.rounded()))°")
                if w.choices.width > Self.fits + 2.5 {
                    LabeledContent {
                        Button("Fit") { w.choices.width = Self.fits }
                    } label: {
                        Text("Too wide to see all at once")
                    }
                }
                Picker("Text", selection: $w.choices.text) { ForEach(Screens.sizes, id: \.width) { Text($0.name).tag($0.width) } }
                    .pickerStyle(.segmented)
                LabeledContent("Letters") { Text(sharpness) }
                slider("Brightness", $w.choices.brightness, 0.3...1, "\(Int(w.choices.brightness * 100))%")
            }
            Section {
                if w.arranged {
                    Button("Put the screens back side by side") { w.tidyUp() }
                } else {
                    hint("To move a screen, look at it and press ⌃⌥G. Look where you want it and press ⌃⌥G again.")
                }
                Toggle("Screens follow when I turn my chair", isOn: $w.choices.chair)
            }
            Section("Pointer") {
                slider("Pointer size", $w.choices.pointer, 1...2.5, String(format: "%.1f×", w.choices.pointer))
                Toggle("Comes to the screen I'm looking at", isOn: $w.choices.bring)
            }
            Section("Everyday") {
                Toggle("Start when I plug in the glasses", isOn: $w.choices.auto)
                Toggle("Turn the laptop's own screen dark to save battery", isOn: $w.choices.dim)
            }
        }.formStyle(.grouped)
    }
    private var reading: some View {
        Form {
            Section {
                Picker("Reading size", selection: $w.choices.zoom) {
                    ForEach(Choices.zooms, id: \.self) { Text($0 == 2 ? "2× (sharpest)" : String(format: "%g×", $0)).tag($0) }
                }
                hint(
                    "⌃⌥F gives a close, still view of one screen. At 2× every dot is exactly as macOS drew it. For bigger letters, choose a larger Text size and stay at 2×. An upright screen fits its full width at 2× with Normal, Large or Largest text."
                )
            }
            Section {
                Toggle("Hold the picture still while I hold still", isOn: $w.choices.steady)
                hint("Stops letters shimmering from tiny head movements. Real turns are followed at once.")
                slider("Sharpening", $w.choices.sharp, 0...1.2, "\(Int((w.choices.sharp * 100).rounded()))%")
                if w.choices.sharp > 0.6 {
                    LabeledContent {
                        Button("Use 35%") { w.choices.sharp = 0.35 }
                    } label: {
                        Text("High sharpening draws halos around letters")
                    }
                } else {
                    hint("About 35% is closest to the original letters.")
                }
            }
            Section("Clarity check") {
                Button(w.checking ? "Hide the test picture" : "Show the test picture") { w.check() }.disabled(w.phase != .on)
                hint(
                    "If the box in the top band looks brighter than the band, or there are waves, the glasses are resizing the picture. In their own menu, under Spatial Screen, turn Stabilizer off, use Follow rather than Anchor, and set Screen Size to its largest. If they look the same but you can't see lines in boxes A to C, the softness comes from the lenses: try IPD Adjustment there, clean the lenses, or use lens inserts if you're nearsighted. ⌃⌥F also hides it."
                )
            }
        }.formStyle(.grouped)
    }
    private var sharpness: String {
        let small = w.choices.spots["\(w.choices.screens)"]?.map(\.scale).min() ?? 1,
            d =
                2 * Lens(size: CGSize(width: 1920, height: 1080), diagonal: w.choices.diagonal).focal
                * tan(w.choices.width * small * .pi / 360) / w.choices.text
        return String(format: "%@ (%.2f dots a point)", d < 1 ? "Blurry" : d < 1.15 ? "Fair" : d < 1.35 ? "Good" : "Very sharp", d)
    }
    private var room: some View {
        Form {
            Picker("Behind the screens", selection: $w.choices.room) {
                Text("Nothing").tag(Room.Mode.off)
                Text("My room").tag(Room.Mode.still)
                Text("My room, live").tag(Room.Mode.live)
            }
            hint(
                "My room: look around once and the Eye paints your room behind the screens, then switches off. Live keeps the camera on, so you also see things move, but it uses more battery."
            )
            slider("Room light", $w.choices.roomLight, 0.1...1, "\(Int(w.choices.roomLight * 100))%")
            if w.choices.room != .off {
                LabeledContent("Now") { Text(stage).foregroundStyle(.secondary) }
                Button("Paint the room again") { w.repaint() }.disabled(w.phase != .on)
            }
            hint(
                "Set the lenses to their darkest, or you'll see the real room and the painted one on top of each other. The room is kept in memory only and never saved."
            )
        }.formStyle(.grouped)
    }
    private var stage: String {
        guard w.phase == .on else { return "Starts with the workspace" }
        switch w.roomStage {
        case .off: return "Waiting"
        case .starting: return "Starting the camera…"
        case .looking(let d): return "Look around: \(Int(d * 100))%"
        case .done: return "Ready, camera off"
        case .live: return "Live"
        case .failed(let m): return m
        }
    }
    private var fit: some View {
        Form {
            Section("Mirror check") {
                Button(w.aiming ? "Now press ⌃⌥R" : "Start mirror check") { w.aim() }.disabled(w.phase != .on || w.aiming)
                hint(
                    "Do this once. Stand in front of a mirror, put the green cross on your own eyes, hold still and press ⌃⌥R. It teaches the app exactly how the sensor sits in your glasses."
                )
            }
            Section("If the screens slide when you turn") {
                slider("Viewing angle", $w.choices.diagonal, 48...64, String(format: "%.1f°", w.choices.diagonal))
                hint(
                    "Best left at 57°. Raising it makes everything smaller and less sharp. Turn slowly: if the screens move further than the room, raise it. If not as far, lower it."
                )
                slider("Extra delay", $w.choices.extraDelay, 0...0.04, "\(Int((w.choices.extraDelay * 1000).rounded())) ms")
                hint("Shake your head: if the screens trail behind, raise it. If they run ahead, lower it.")
            }
        }.formStyle(.grouped)
    }
    private var keys: some View {
        Form {
            key("⌃⌥R", "Put the main screen where I'm looking")
            key("⌃⌥F", "Read: close and still, then whole screen, then back")
            key("⌃⌥D", "Swap light and dark on this screen")
            key("⌃⌥G", "Pick up the screen I'm looking at, or put it down")
            key("⌃⌥←  ⌃⌥→", "Bring the next screen in front of me")
            key("⌃⌥1  ⌃⌥2  ⌃⌥3", "Bring the left, middle or right screen to me")
            key("⌃⌥O", "Turn this screen upright, or back")
            key("⌃⌥P", "Bring the pointer to me")
            key("⌃⌥B", "My room behind the screens, on or off")
            key("⌃⌥=  ⌃⌥−", "Bigger, smaller")
            key("⌃⌥W", "Start or stop")
            Section {
                Link("Open the guide", destination: About.guide)
                LabeledContent("Version") { Text(About.version) }
                hint("Not made or supported by XREAL.")
            }
        }.formStyle(.grouped)
    }
    private func hint(_ t: String) -> some View {
        Text(t).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    private func key(_ k: String, _ t: String) -> some View { LabeledContent(t) { Text(k).monospaced() } }
    private func slider(_ t: String, _ v: Binding<Double>, _ r: ClosedRange<Double>, _ s: String) -> some View {
        LabeledContent(t) {
            HStack {
                Slider(value: v, in: r).labelsHidden().accessibilityLabel(t)
                Text(s).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
            }
        }
    }
}
