import AppKit
import OSLog
import UniformTypeIdentifiers

// MARK: - Finder Quick Action
//
// Finder → right-click videos → Quick Actions → Quash. A no-UI action extension:
// it collects the selected files and opens them with the containing Quash app,
// which adds them to its queue (it doesn't start encoding).
//
// It must never hand items back to Finder. Returned items replace the selection
// (Editor role), so it finishes with `returningItems: nil`, and Info.plist declares
// the Viewer role. Together these are why it can't modify or delete the user's file.
//
// Finder offers each selected movie as a file representation, not a file URL, so the
// original is requested *in place* (never a temporary copy: Quash saves its output
// next to the source). Opening the files with the app — like Finder's Open With — is
// what gives the sandboxed app permission to read them.

private let log = Logger(subsystem: "HunterCamera.Quash", category: "QuickAction")

final class ActionRequestHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        let providers = (context.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        log.notice("Quick Action: \(providers.count) attachment(s): \(providers.map(\.registeredTypeIdentifiers).description, privacy: .public)")

        let group = DispatchGroup()
        let lock = NSLock()
        var fileURLs: [URL] = []
        func collect(_ url: URL) { lock.lock(); fileURLs.append(url); lock.unlock() }

        for provider in providers {
            if let movieType = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
                group.enter()
                provider.loadInPlaceFileRepresentation(forTypeIdentifier: movieType) { url, isInPlace, error in
                    defer { group.leave() }
                    guard let url, isInPlace else {
                        log.error("Quick Action: no in-place file for \(movieType, privacy: .public): \(error?.localizedDescription ?? "copy only", privacy: .public)")
                        return
                    }
                    collect(url)
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                    defer { group.leave() }
                    let url = (item as? URL)
                        ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    guard let url, url.isFileURL else {
                        log.error("Quick Action: no file URL: \(error?.localizedDescription ?? "unknown", privacy: .public)")
                        return
                    }
                    collect(url)
                }
            }
        }

        group.notify(queue: .main) {
            log.notice("Quick Action: opening \(fileURLs.count) file(s) in Quash")
            guard !fileURLs.isEmpty, let appURL = Self.containingAppURL() else {
                context.completeRequest(returningItems: nil, completionHandler: nil)
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            log.notice("Quick Action: launching \(appURL.path, privacy: .public)")
            NSWorkspace.shared.open(fileURLs, withApplicationAt: appURL, configuration: configuration) { app, error in
                if let error {
                    log.error("Quick Action: could not open files in Quash: \(String(describing: error), privacy: .public)")
                } else {
                    log.notice("Quick Action: handed files to Quash (pid \(app?.processIdentifier ?? -1))")
                }
                DispatchQueue.main.async {
                    context.completeRequest(returningItems: nil, completionHandler: nil)
                }
            }
        }
    }

    /// The Quash.app this extension is embedded in (…/Quash.app/Contents/PlugIns/QuashAction.appex),
    /// so a debug build's action opens that same build. Falls back to Launch Services.
    private static func containingAppURL() -> URL? {
        let app = Bundle.main.bundleURL
            .deletingLastPathComponent()   // PlugIns
            .deletingLastPathComponent()   // Contents
            .deletingLastPathComponent()   // Quash.app
        if app.pathExtension == "app" { return app }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "HunterCamera.Quash")
    }
}
