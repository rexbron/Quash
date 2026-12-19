import Foundation
import os
import VideoToolbox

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

    // MARK: Hardware

    /// True when a hardware HEVC encoder session can be created. Probed once.
    nonisolated static let hardwareHEVCAvailable: Bool = {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 1920, height: 1080,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
            ] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if let session { VTCompressionSessionInvalidate(session) }
        log.info("Hardware HEVC: \(status == noErr) (status \(status))")
        return status == noErr
    }()

    // MARK: Files

    ///
    /// Reads the file system every time. Don't use `URL.resourceValues` here: it caches
    /// values on the URL, so polling a growing file (the encoder's early-abort check)
    /// and measuring it later through the same URL returns the stale, smaller size.
    nonisolated static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// Copies `src` to `dst`, replacing any existing file.
    ///
    /// Tries an APFS copy-on-write clone first (instant, no extra disk space).
    /// Falls back to a chunked copy (e.g. cross-volume or network destinations),
    /// calling `progress(0…1)` as each chunk lands.
    nonisolated static func copyFile(from src: URL, to dst: URL,
                                     progress: ((Double) -> Void)? = nil) throws {
        try? FileManager.default.removeItem(at: dst)

        let cloned = src.withUnsafeFileSystemRepresentation { srcPath in
            dst.withUnsafeFileSystemRepresentation { dstPath in
                guard let srcPath, let dstPath else { return false }
                return clonefile(srcPath, dstPath, 0) == 0
            }
        }
        if cloned {
            progress?(1.0)
            return
        }

        log.info("clonefile unavailable — chunked copy for \(src.lastPathComponent)")
        let totalBytes = fileSize(src) ?? 0
        guard FileManager.default.createFile(atPath: dst.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: dst])
        }
        do {
            let input  = try FileHandle(forReadingFrom: src)
            let output = try FileHandle(forWritingTo: dst)
            defer { try? input.close(); try? output.close() }

            var copied: Int64 = 0
            while let chunk = try input.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
                copied += Int64(chunk.count)
                if totalBytes > 0 { progress?(Double(copied) / Double(totalBytes)) }
            }
            progress?(1.0)
        } catch {
            try? FileManager.default.removeItem(at: dst)   // don't leave a partial file behind
            throw error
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
