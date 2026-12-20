import AppKit
import Foundation
import Testing
@testable import Quash

@MainActor
@Suite("quash:// URL handling")
struct AppStateTests {

    private func openURL(_ values: [String], scheme: String = "quash", host: String = "open") -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.queryItems = values.map { URLQueryItem(name: "url", value: $0) }
        return c.url!
    }

    @Test("Decodes every file URL")
    func decodesFiles() {
        let state = AppState()
        state.handleIncomingURL(openURL(["file:///Movies/a.mov", "file:///Movies/b%20c.mp4"]))
        #expect(state.pendingURLs.map(\.path) == ["/Movies/a.mov", "/Movies/b c.mp4"])
    }

    @Test("Drops non-file URLs")
    func rejectsRemoteURLs() {
        let state = AppState()
        state.handleIncomingURL(openURL(["https://example.com/x.mov", "file:///Movies/a.mov"]))
        #expect(state.pendingURLs.map(\.path) == ["/Movies/a.mov"])
    }

    @Test("Ignores other schemes, other hosts, and URLs with no files", arguments: [
        URL(string: "other://open?url=file:///a.mov")!,
        URL(string: "quash://close?url=file:///a.mov")!,
        URL(string: "quash://open?url=https://example.com/a.mov")!,
        URL(string: "quash://open")!,
    ])
    func ignoresInvalid(url: URL) {
        let state = AppState()
        state.pendingURLs = [URL(fileURLWithPath: "/existing.mov")]
        state.handleIncomingURL(url)
        #expect(state.pendingURLs == [URL(fileURLWithPath: "/existing.mov")])
    }
}

/// Files handed over by the Finder Quick Action, Open With, or the Dock icon.
@MainActor
@Suite("Opening files from outside the app")
struct OpenFilesTests {

    @Test("Opened files queue up for the window, after any already waiting")
    func filesAreQueued() {
        let delegate = AppDelegate()
        delegate.appState.pendingURLs = [URL(fileURLWithPath: "/Movies/waiting.mov")]
        delegate.application(NSApplication.shared, open: [URL(fileURLWithPath: "/Movies/a.mov"),
                                                          URL(fileURLWithPath: "/Movies/b.mp4")])
        #expect(delegate.appState.pendingURLs.map(\.path) == ["/Movies/waiting.mov", "/Movies/a.mov", "/Movies/b.mp4"])
    }

    @Test("quash:// URLs still work through the same path")
    func quashURLs() {
        let delegate = AppDelegate()
        delegate.application(NSApplication.shared, open: [URL(string: "quash://open?url=file:///Movies/a.mov")!])
        #expect(delegate.appState.pendingURLs.map(\.path) == ["/Movies/a.mov"])
    }

    @Test("Opening files reopens the window only when none is showing", arguments: [false, true])
    func reopensWindow(windowShowing: Bool) {
        let delegate = AppDelegate()
        delegate.hasVisibleMainWindow = { windowShowing }
        var asked = false
        delegate.appState.setShowMainWindow { asked = true }
        delegate.application(NSApplication.shared, open: [URL(fileURLWithPath: "/Movies/a.mov")])
        #expect(asked == !windowShowing)
    }
}

@MainActor
@Suite("BatchQueue")
struct BatchQueueTests {

    @Test("Output goes next to the source, numbered when the name is taken")
    func autoOutputURL() throws {
        let dir = try TemporaryDirectory()
        let input = dir.file("clip.mov")

        #expect(BatchQueue.autoOutputURL(for: input).lastPathComponent == "clip_quash.mp4")

        FileManager.default.createFile(atPath: dir.file("clip_quash.mp4").path, contents: nil)
        #expect(BatchQueue.autoOutputURL(for: input).lastPathComponent == "clip_quash_2.mp4")

        FileManager.default.createFile(atPath: dir.file("clip_quash_2.mp4").path, contents: nil)
        #expect(BatchQueue.autoOutputURL(for: input).lastPathComponent == "clip_quash_3.mp4")
    }

    @Test("Adding files creates pending items with the given settings")
    func addItems() {
        let queue = BatchQueue()
        queue.addItems(urls: [URL(fileURLWithPath: "/tmp/a.mov"), URL(fileURLWithPath: "/tmp/b.mov")],
                       targetSizeMB: 25, allowResolutionReduce: false)
        #expect(queue.items.count == 2)
        #expect(queue.items.allSatisfy { $0.status == .pending && $0.targetSizeMB == 25 && !$0.allowResolutionReduce })
        #expect(queue.items[0].outputURL.lastPathComponent == "a_quash.mp4")
    }

    @Test("Settings changes apply only to pending items")
    func updatePendingSettings() {
        let queue = BatchQueue()
        queue.addItems(urls: [URL(fileURLWithPath: "/tmp/a.mov"), URL(fileURLWithPath: "/tmp/b.mov")],
                       targetSizeMB: 25, allowResolutionReduce: false)
        queue.items[0].status = .done

        queue.updatePendingSettings(targetSizeMB: 100, allowResolutionReduce: true)

        #expect(queue.items[0].targetSizeMB == 25)
        #expect(queue.items[1].targetSizeMB == 100)
        #expect(queue.items[1].allowResolutionReduce)
    }

    @Test("Overall progress averages done, encoding, and pending items")
    func overallProgress() {
        let queue = BatchQueue()
        #expect(queue.overallProgress == 0)

        queue.addItems(urls: ["a", "b", "c", "d"].map { URL(fileURLWithPath: "/tmp/\($0).mov") },
                       targetSizeMB: 25, allowResolutionReduce: false)
        queue.items[0].status = .done
        queue.items[1].status = .encoding
        queue.items[1].progress = EncodingProgress(framesEncoded: 50, totalFrames: 100)
        // items 2 and 3 pending

        #expect(queue.overallProgress == 0.375)   // (1 + 0.5 + 0 + 0) / 4
        #expect(queue.completedCount == 1)
    }

    @Test("Clearing and removing items")
    func clearAndRemove() {
        let queue = BatchQueue()
        queue.addItems(urls: ["a", "b", "c"].map { URL(fileURLWithPath: "/tmp/\($0).mov") },
                       targetSizeMB: 25, allowResolutionReduce: false)
        queue.items[0].status = .done

        queue.clearCompleted()
        #expect(queue.items.map(\.filename) == ["b.mov", "c.mov"])

        queue.removeItem(id: queue.items[0].id)
        #expect(queue.items.map(\.filename) == ["c.mov"])
    }
}

/// The Finder Quick Action once declared the Editor role. Finder replaces the selected
/// file with whatever an Editor action returns; ours returned nothing, so the user's
/// video was deleted. Checks the extension as actually embedded in the app.
@Suite("Finder Quick Action safety")
struct QuickActionTests {

    private func extensionAttributes() throws -> [String: Any] {
        let plugIns = try #require(Bundle.main.builtInPlugInsURL)
        let info = plugIns.appendingPathComponent("QuashAction.appex/Contents/Info.plist")
        let plist = try #require(NSDictionary(contentsOf: info) as? [String: Any], "missing \(info.path)")
        let ext = try #require(plist["NSExtension"] as? [String: Any])
        return try #require(ext["NSExtensionAttributes"] as? [String: Any])
    }

    @Test("Declares the Viewer role, so Finder never replaces the selected file")
    func viewerRole() throws {
        let role = try extensionAttributes()["NSExtensionServiceRoleType"] as? String
        #expect(role == "NSExtensionServiceRoleTypeViewer")
    }

    @Test("Only offered for movies")
    func moviesOnly() throws {
        let rule = try #require(try extensionAttributes()["NSExtensionActivationRule"] as? [String: Any])
        #expect(Set(rule.keys) == ["NSExtensionActivationSupportsMovieWithMaxCount"])
    }
}
