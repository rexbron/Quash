import SwiftUI
import Combine
import UserNotifications

// MARK: - Quash App
//
// Videos arrive from the window (drop, Browse), and from outside through the app
// delegate: the Finder Quick Action (QuashAction), Open With, the Dock icon, and
// quash://open?url=<file-url>&url=… URLs. They're added to the queue, not started.

@main
struct QuashApp: App {

    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        // Registered here, not by a window: a launch to open files (the Quick Action with
        // Quash closed) creates no window, so nothing in a window could ever reopen one.
        let _ = appDelegate.appState.setShowMainWindow { [openWindow] in
            openWindow(id: Self.mainWindowID)
        }

        WindowGroup(id: Self.mainWindowID) {
            ContentView()
                .environmentObject(appDelegate.appState)
        }
        // Opened files must not spawn a window each (every window has its own queue).
        // AppDelegate.application(_:open:) delivers them, reopening a window if needed.
        .handlesExternalEvents(matching: [])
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
        .handlesExternalEvents(matching: [])     // otherwise opened files pop up the Log window
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {

    /// Owned here so files opened from outside the app can reach the window.
    let appState = AppState()

    /// Temp file for oscillation recovery. Per-encode UUID avoids collisions
    /// when multiple encodes run concurrently.
    nonisolated static func tmpBestURL(id: UUID) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("quash_tmp_best_\(id.uuidString).mp4")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Clean up any temp file orphaned by a previous crash or force-quit.
        cleanUpTempFiles()

        // Request notification permission for encode-complete alerts.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { EncoderSupport.log.error("Notification auth error: \(error.localizedDescription)") }
            EncoderSupport.log.info("Notifications \(granted ? "granted" : "denied")")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Normal quit — clean up if an encode was running.
        cleanUpTempFiles()
    }

    /// Files from the Quick Action, Open With, or the Dock icon, and quash:// URLs.
    /// The window's queue picks them up from `appState.pendingURLs`.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "quash" {
            appState.handleIncomingURL(url)
        }
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { appState.pendingURLs += files }
        EncoderSupport.log.info("Opened \(urls.count) item(s) from outside Quash")

        // Bring a window back if they were all closed; otherwise the files wait unseen.
        if hasVisibleMainWindow() {
            mainWindow()?.makeKeyAndOrderFront(nil)
        } else {
            appState.showMainWindow?()
        }
        // The Quick Action can't activate Quash for us: under cooperative activation only
        // the frontmost app (Finder, not the extension) may hand activation over. So come
        // forward ourselves, as the files arrive in response to the user's click.
        NSApp.activate()
    }

    private func mainWindow() -> NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(QuashApp.mainWindowID) == true }
    }

    /// Whether a main window (not the Log window) is on screen. Replaceable for tests.
    var hasVisibleMainWindow: () -> Bool = {
        NSApp.windows.contains {
            $0.isVisible && $0.identifier?.rawValue.hasPrefix(QuashApp.mainWindowID) == true
        }
    }

    // MARK: - Helpers

    private func cleanUpTempFiles() {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
        if let contents = try? fm.contentsOfDirectory(atPath: tmpDir.path) {
            for name in contents where name.hasPrefix("quash_tmp_best_") || name.hasPrefix("quash_work_") {
                try? fm.removeItem(at: tmpDir.appendingPathComponent(name))
            }
        }
    }
}

// MARK: - Dock Progress

/// Shows / updates / clears a progress bar on the app's Dock tile.
@MainActor
enum DockProgress {

    private static var indicator: NSProgressIndicator?

    static func show(percent: Double) {
        // Progress arrives several times a second; skip redraws the eye can't see.
        if let indicator, abs(indicator.doubleValue - percent) < 0.005 { return }
        let tile = NSApp.dockTile
        if indicator == nil {
            let pi = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: tile.size.width, height: 16))
            pi.style            = .bar
            pi.minValue         = 0
            pi.maxValue         = 1
            pi.isIndeterminate  = false
            let container       = NSImageView(frame: NSRect(origin: .zero, size: tile.size))
            container.image     = NSApp.applicationIconImage
            container.addSubview(pi)
            pi.frame.origin     = NSPoint(x: 2, y: 2)
            pi.frame.size.width = tile.size.width - 4
            tile.contentView    = container
            indicator           = pi
        }
        indicator?.doubleValue = percent
        tile.display()
    }

    static func clear() {
        NSApp.dockTile.contentView = nil
        NSApp.dockTile.badgeLabel  = nil
        NSApp.dockTile.display()
        indicator = nil
    }
}

// MARK: - Encode Notifications

/// Posts macOS system notifications for encode lifecycle events.
@MainActor
enum EncodeNotifications {

    private static let categoryID = "ENCODE_COMPLETE"

    static func postComplete(sizeMB: Double, duration: Double, filename: String) {
        post(title: "Encode Complete",
             body: String(format: "%@ quashed to %.1f MB in %@",
                          filename, sizeMB, EncodingProgress.formatClock(duration)),
             id: "encode-done-\(UUID())")
    }

    static func postFailed(filename: String, message: String) {
        post(title: "Encode Failed", body: "\(filename): \(message)",
             sound: .defaultCritical, id: "encode-failed-\(UUID())")
    }

    static func postCancelledWithResult(sizeMB: Double, filename: String) {
        post(title: "Encode Cancelled — Best Result Saved",
             body: String(format: "%@ — %.1f MB saved", filename, sizeMB),
             id: "encode-cancelled-\(UUID())")
    }

    static func postQueueComplete(count: Int) {
        post(title: "Queue Complete",
             body: count == 1 ? "1 file quashed." : "\(count) files quashed.",
             id: "queue-done")
    }

    static func postQueueCompleteWithFailures(success: Int, total: Int) {
        post(title: "Queue Complete", body: "\(success) of \(total) files quashed successfully.",
             sound: .defaultCritical, id: "queue-done")
    }

    private static func post(title: String, body: String,
                             sound: UNNotificationSound = .default, id: String) {
        let content                = UNMutableNotificationContent()
        content.title              = title
        content.body               = body
        content.sound              = sound
        content.categoryIdentifier = categoryID
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { EncoderSupport.log.error("Notification post failed: \(error.localizedDescription)") }
        }
    }
}

// MARK: - App State

/// Shared state ContentView observes for files opened from outside the window.
@MainActor
final class AppState: ObservableObject {

    /// Files opened from outside the window (Quick Action, Open With, Dock, quash://).
    /// ContentView adds them to its queue and clears this.
    @Published var pendingURLs: [URL] = []

    /// Opens a main window; set by QuashApp from its body.
    private(set) var showMainWindow: (() -> Void)?

    func setShowMainWindow(_ action: @escaping () -> Void) {
        showMainWindow = action
    }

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
