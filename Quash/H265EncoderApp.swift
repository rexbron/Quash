import SwiftUI
import Combine

// MARK: - Quash App
//
// Registers the "quash://" URL scheme so the QuashAction extension
// can open the app and pass selected video files from Finder.
//
// URL format: quash://open?url=<file-url>&url=<file-url>...

@main
struct QuashApp: App {

    @StateObject private var appState = AppState()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .onOpenURL { url in
                    appState.handleIncomingURL(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .windowArrangement) {
                Button("Show Log") { openWindow(id: "log") }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
            }
        }

        Window("Log", id: "log") {
            LogView()
        }
        .windowResizability(.contentMinSize)
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {

    /// Temp file written during encode for oscillation recovery.
    nonisolated static let tmpBestURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("quash_tmp_best.mp4")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Clean up any temp file orphaned by a previous crash or force-quit.
        cleanUpTempFiles()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Normal quit — clean up if an encode was running.
        cleanUpTempFiles()
    }

    // MARK: - Helpers

    private func cleanUpTempFiles() {
        let fm = FileManager.default
        if fm.fileExists(atPath: AppDelegate.tmpBestURL.path) {
            try? fm.removeItem(at: AppDelegate.tmpBestURL)
        }
    }
}

// MARK: - App State

/// Shared state ContentView observes for externally-opened files.
/// When the Finder Quick Action opens Quash with a quash:// URL,
/// AppState decodes it and publishes the file URLs for ContentView.
@MainActor
final class AppState: ObservableObject {

    /// File URLs received from the Finder Quick Action.
    /// ContentView observes this and loads the first URL automatically.
    @Published var pendingURLs: [URL] = []

    func handleIncomingURL(_ url: URL) {
        guard url.scheme == "quash", url.host == "open" else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let urls: [URL] = components?.queryItems?
            .filter   { $0.name == "url" }
            .compactMap { $0.value.flatMap { URL(string: $0) } }
            .filter   { $0.isFileURL }   // reject non-file:// URLs (http, ftp, etc.)
            ?? []
        guard !urls.isEmpty else { return }
        pendingURLs = urls
    }
}
