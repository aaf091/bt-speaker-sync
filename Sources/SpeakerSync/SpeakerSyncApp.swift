import SwiftUI

@main
struct SpeakerSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Speaker Sync", id: "main") {
            ContentView().environmentObject(delegate.model)
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let i = CommandLine.arguments.firstIndex(of: "--diagnose"), i + 1 < CommandLine.arguments.count {
            diagnose(logPath: CommandLine.arguments[i + 1], names: Array(CommandLine.arguments[(i + 2)...]))
        }
    }

    // Closing the window stops the app, so the Mac's sound always returns to normal.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { model.core.shutdown() }

    /// `--diagnose <log file> <device name>...` plays to the named outputs, very quietly,
    /// for 6 s, logs the engine state each second, saves a picture of the window beside the log and quits. Saved settings are untouched.
    private func diagnose(logPath: String, names: [String]) {
        let core = AudioCore()
        var quiet = SpeakerSettings()
        quiet.volume = 0.1
        let chosen = listOutputDevices().filter { names.contains($0.name) }
        core.apply(CoreConfig(running: true, speakers: Dictionary(uniqueKeysWithValues: chosen.map { ($0.id, quiet) }),
                              master: 0.3))
        Task {
            var log = "outputs: \(chosen.map(\.name))\n"
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(1))
                log += core.describe() + "\n"  // before status, which resets the meters
                core.status { _ in }
                try? log.write(toFile: logPath, atomically: true, encoding: .utf8)
            }
            if let view = NSApp.windows.first(where: \.isVisible)?.contentView,
               let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: image)
                try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: logPath + ".png"))
            }
            core.shutdown()
            NSApp.terminate(nil)
        }
    }
}
