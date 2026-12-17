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
