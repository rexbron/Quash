import SwiftUI
import Combine
import UserNotifications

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
        let content         = UNMutableNotificationContent()
        content.title       = "Encode Complete"
        content.body        = String(format: "%@ quashed to %.1f MB in %@",
                                     filename, sizeMB, formatDuration(duration))
        content.sound       = .default
        content.categoryIdentifier = categoryID
        post(content, id: "encode-done")
    }

    static func postFailed(filename: String, message: String) {
        let content         = UNMutableNotificationContent()
        content.title       = "Encode Failed"
        content.body        = "\(filename): \(message)"
        content.sound       = .defaultCritical
        content.categoryIdentifier = categoryID
        post(content, id: "encode-failed")
    }

    static func postCancelledWithResult(sizeMB: Double, filename: String) {
        let content         = UNMutableNotificationContent()
        content.title       = "Encode Cancelled — Best Result Saved"
        content.body        = String(format: "%@ — %.1f MB saved", filename, sizeMB)
        content.sound       = .default
        content.categoryIdentifier = categoryID
        post(content, id: "encode-cancelled")
    }

    static func postQueueComplete(count: Int) {
        let content         = UNMutableNotificationContent()
        content.title       = "Queue Complete"
        content.body        = count == 1 ? "1 file quashed." : "\(count) files quashed."
        content.sound       = .default
        content.categoryIdentifier = categoryID
        post(content, id: "queue-done")
    }

    static func postQueueCompleteWithFailures(success: Int, total: Int) {
        let content         = UNMutableNotificationContent()
        content.title       = "Queue Complete"
        content.body        = "\(success) of \(total) files quashed successfully."
        content.sound       = .defaultCritical
        content.categoryIdentifier = categoryID
        post(content, id: "queue-done")
    }

    // MARK: Helpers

    private static func post(_ content: UNNotificationContent, id: String) {
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { EncoderSupport.log.error("Notification post failed: \(error.localizedDescription)") }
        }
    }

    private static func formatDuration(_ s: Double) -> String {
        let t = Int(s); let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                     : String(format: "%d:%02d", m, sec)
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
