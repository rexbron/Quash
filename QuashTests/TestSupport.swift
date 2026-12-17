import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import Quash

extension Tag {
    /// Tests that run real encodes. Slower (seconds each); filter them out for quick runs.
    @Tag static var integration: Self
}

/// A uniquely named scratch directory, deleted when the value is released.
final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuashTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    deinit { try? FileManager.default.removeItem(at: url) }
}

struct TestTimeout: Error, CustomStringConvertible {
    let description = "Timed out waiting for the encoder to finish"
}

enum TestMedia {

    /// Writes a synthetic H.264 clip (no audio) to `url`.
    ///
    /// Frames are 8×8 blocks of pseudo-random gray levels that change every frame,
    /// so the content is hard to compress and output size responds clearly to the
    /// quality setting. Deterministic, so runs are repeatable.
    static func makeClip(at url: URL,
                         width: Int = 640, height: Int = 360,
                         fps: Int32 = 30, seconds: Int = 3,
                         bitrate: Int = 8_000_000) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey:  AVVideoCodecType.h264,
            AVVideoWidthKey:  width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<(Int(fps) * seconds) {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            let buffer = try makeFrame(width: width, height: height, seed: UInt32(frame))
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func makeFrame(width: Int, height: Int, seed: UInt32) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let pb else { throw CocoaError(.featureUnsupported) }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { throw CocoaError(.featureUnsupported) }
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        let pixels = base.assumingMemoryBound(to: UInt8.self)

        for y in 0..<height {
            let row = pixels + y * rowBytes
            for x in 0..<width {
                // Cheap integer hash of (block x, block y, frame) → gray level.
                var h = UInt32(x / 8) &* 73_856_093 ^ UInt32(y / 8) &* 19_349_663 ^ seed &* 83_492_791
                h ^= h >> 13; h &*= 0x5bd1_e995; h ^= h >> 15
                let v = UInt8(truncatingIfNeeded: h)
                let p = row + x * 4
                p[0] = v; p[1] = v; p[2] = v; p[3] = 255
            }
        }
        return pb
    }
}

extension VideoEncoder {
    /// Polls until the encoder reaches `.done`, returning its result.
    func waitForResult(timeout: Duration = .seconds(180)) async throws -> EncodingResult {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if case .done(let result) = state { return result }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TestTimeout()
    }
}
