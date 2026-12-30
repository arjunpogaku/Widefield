import SwiftUI

@main struct Entry {
    static func main() { if CommandLine.arguments.contains("--test") { WorkspaceTest.run() } else { WidefieldApp.main() } }
}

final class Stay: NSObject, NSApplicationDelegate {
    @MainActor static var workspace: Workspace?
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    /// Turns the camera off and gives the Mac its own screens back before quitting.
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        guard let w = Self.workspace else { return .terminateNow }
        Task { @MainActor in
            await w.leave()
            a.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
struct ShowControls: View {
    @Environment(\.openWindow) private var open
    var body: some View {
        Button("Settings…") {
            open(id: "main")
            NSApp.activate()
        }
    }
}
struct WidefieldApp: App {
    @NSApplicationDelegateAdaptor(Stay.self) private var stay
    @StateObject private var w: Workspace
    init() {
        let k = Workspace()
        Stay.workspace = k
        _w = StateObject(wrappedValue: k)
    }
    var body: some Scene {
        Window(About.name, id: "main") { Controls(w: w) }.windowResizability(.contentSize)
            .commands { CommandGroup(replacing: .help) { Link("Widefield Help", destination: About.guide) } }
        MenuBarExtra(About.name, systemImage: "rectangle.split.3x1") {
            Button(w.phase == .off ? "Start" : "Stop") { w.phase == .off ? w.start() : w.stop() }.disabled(
                w.phase == .starting || w.phase == .stopping)
            Button("Recentre") { w.recentre() }.disabled(w.phase != .on)
            Button(w.reading == .off ? "Read the screen I'm looking at" : w.reading == .close ? "Show the whole screen" : "Stop reading") {
                w.read()
            }.disabled(w.phase != .on)
            Button(w.holding ? "Put the screen down" : "Move the screen I'm looking at") { w.grab() }.disabled(w.phase != .on)
            Button("Turn this screen upright or back") { w.stand() }.disabled(w.phase != .on)
            Toggle("My room behind the screens", isOn: Binding(get: { w.choices.room != .off }, set: { _ in w.toggleRoom() }))
            Divider()
            ShowControls()
            Button("Quit Widefield") { NSApp.terminate(nil) }
        }
    }
}

enum About {
    static let name = "Widefield"
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }
    /// The guide travels inside the app, so it works offline and always matches this version.
    static var guide: URL { Bundle.main.url(forResource: "User guide", withExtension: "html") ?? Bundle.main.bundleURL }
}
