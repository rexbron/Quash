import Foundation
import os.log

// MARK: - Encoder support types
// Isolated in a caseless enum to prevent Swift 6 from inferring @MainActor
// from VideoEncoder (which is @MainActor) onto these declarations.

enum EncoderSupport {

    nonisolated static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Quash",
        category:  "VideoEncoder"
    )

    // MARK: APFS clone helper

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

final class CancelFlag: @unchecked Sendable {
    nonisolated(unsafe) var cancelled = false
    nonisolated init() {}
}

// MARK: - Abort Info

final class AbortInfo: @unchecked Sendable {
    nonisolated(unsafe) var abortedEarly    = false
    nonisolated(unsafe) var framesAtAbort   = 0
    nonisolated(unsafe) var rawBytesAtAbort: Int64 = 0
    nonisolated init() {}
}
