import Foundation
import os

// MARK: - Quash logger wrapper
//
// Forwards every message to os.log (for Console.app / command-line tools)
// AND appends it to LogStore so the in-app log window can display it.

struct QuashLog: Sendable {
    private let osLog: Logger

    init(subsystem: String, category: String) {
        osLog = Logger(subsystem: subsystem, category: category)
    }

    nonisolated func debug(_ message: String) {
        osLog.debug("\(message, privacy: .public)")
        LogStore.post(message, level: .debug)
    }

    nonisolated func info(_ message: String) {
        osLog.info("\(message, privacy: .public)")
        LogStore.post(message, level: .info)
    }

    nonisolated func warning(_ message: String) {
        osLog.warning("\(message, privacy: .public)")
        LogStore.post(message, level: .warning)
    }

    nonisolated func error(_ message: String) {
        osLog.error("\(message, privacy: .public)")
        LogStore.post(message, level: .error)
    }
}

// MARK: - Encoder support types
// Isolated in a caseless enum to prevent Swift 6 from inferring @MainActor
// from VideoEncoder (which is @MainActor) onto these declarations.

enum EncoderSupport {

    nonisolated static let log = QuashLog(
        subsystem: Bundle.main.bundleIdentifier ?? "Quash",
        category:  "VideoEncoder"
    )

    // MARK: File copy helpers

    /// Copy file from src to dst with optional progress reporting.
    /// Tries APFS clonefile first (instant CoW). Falls back to chunked I/O for
    /// network destinations, calling progress(0.0…1.0) as each chunk is written.
    nonisolated static func copyFile(from src: URL, to dst: URL,
                                      progress: ((Double) -> Void)? = nil) throws {
        try? FileManager.default.removeItem(at: dst)

        // Try fast APFS copy-on-write clone
        let cloned = dst.withUnsafeFileSystemRepresentation { dstPath -> Bool in
            src.withUnsafeFileSystemRepresentation { srcPath -> Bool in
                guard let s = srcPath, let d = dstPath else { return false }
                return Darwin.clonefile(s, d, 0) == 0
            }
        }
        if cloned {
            progress?(1.0)
            log.info("copyFile: clonefile succeeded for \(src.lastPathComponent)")
            return
        }

        // Chunked copy — works on network destinations and reports progress
        log.info("copyFile: clonefile unavailable — chunked copy for \(src.lastPathComponent)")
        let totalBytes = (try? FileManager.default.attributesOfItem(atPath: src.path))?[.size] as? Int64 ?? 0
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let input  = try FileHandle(forReadingFrom: src)
        let output = try FileHandle(forWritingTo: dst)
        defer { try? input.close(); try? output.close() }

        let chunkSize = 4 * 1024 * 1024  // 4 MB chunks
        var copied: Int64 = 0
        while true {
            let data = input.readData(ofLength: chunkSize)
            if data.isEmpty { break }
            output.write(data)
            copied += Int64(data.count)
            if totalBytes > 0 { progress?(Double(copied) / Double(totalBytes)) }
        }
        progress?(1.0)
    }

    /// Copy-on-write clone via clonefile(2). Falls back to regular copy on non-APFS.
    @discardableResult
    nonisolated static func cloneFile(from src: URL, to dst: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: src.path) else {
            log.error("cloneFile: source does not exist: \(src.lastPathComponent)")
            return false
        }
        let cloned = dst.withUnsafeFileSystemRepresentation { dstPath -> Bool in
            src.withUnsafeFileSystemRepresentation { srcPath -> Bool in
                guard let srcPath, let dstPath else { return false }
                return Darwin.clonefile(srcPath, dstPath, 0) == 0
            }
        }
        if cloned { return true }
        log.info("clonefile unavailable — using regular copy for \(src.lastPathComponent)")
        do {
            try FileManager.default.copyItem(at: src, to: dst)
            return true
        } catch {
            log.error("cloneFile copy fallback failed: \(error.localizedDescription)")
            return false
        }
    }
}

// MARK: - Cancel Flag

final class CancelFlag: Sendable {
    private let _lock = OSAllocatedUnfairLock(initialState: false)

    nonisolated var cancelled: Bool {
        get { _lock.withLock { $0 } }
        set { _lock.withLock { $0 = newValue } }
    }

    nonisolated init() {}
}

// MARK: - Abort Info

final class AbortInfo: Sendable {
    private struct State {
        var abortedEarly    = false
        var framesAtAbort   = 0
        var rawBytesAtAbort: Int64 = 0
    }

    private let _lock = OSAllocatedUnfairLock(initialState: State())

    nonisolated func read() -> (abortedEarly: Bool, framesAtAbort: Int, rawBytesAtAbort: Int64) {
        _lock.withLock { ($0.abortedEarly, $0.framesAtAbort, $0.rawBytesAtAbort) }
    }

    nonisolated func setAborted(frames: Int, rawBytes: Int64) {
        _lock.withLock {
            $0.abortedEarly    = true
            $0.framesAtAbort   = frames
            $0.rawBytesAtAbort = rawBytes
        }
    }

    nonisolated init() {}
}
