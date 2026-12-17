import AVFoundation
import Foundation
import Testing
@testable import Quash

/// End-to-end encodes of a generated clip. These exercise the real convergence
/// loop and the shared hardware encoder, so they run one at a time.
@MainActor
@Suite("Encoder end to end", .serialized, .tags(.integration))
final class EncoderIntegrationTests {

    let dir: TemporaryDirectory
    let source: URL

    init() async throws {
        dir = try TemporaryDirectory()
        source = dir.file("source.mov")
        try await TestMedia.makeClip(at: source)
    }

    @Test("Output is HEVC, under the target size, and the same length")
    func hitsTargetSize() async throws {
        let sourceBytes = try #require(EncoderSupport.fileSize(source))
        let targetMB = Double(sourceBytes) * 0.4 / 1_000_000
        let output = dir.file("out.mp4")

        let encoder = VideoEncoder()
        encoder.encode(config: EncodingConfig(targetFileSizeMB: targetMB, inputURL: source, outputURL: output))
        let result = try await encoder.waitForResult()

        guard case .success(let url, let sizeMB, _, _) = result else {
            Issue.record("Expected success, got \(result)")
            return
        }
        #expect(url == output)
        let onDisk = Double(try #require(EncoderSupport.fileSize(output)))
        #expect(onDisk <= targetMB * 1_000_000, "on disk \(onDisk) B, target \(targetMB) MB")
        #expect(abs(sizeMB - onDisk / 1_000_000) < 0.001)

        let asset = AVURLAsset(url: output)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)

        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 3.0) < 0.2)
    }

    @Test("A target smaller than the container overhead fails with a clear error")
    func targetTooSmall() async throws {
        let encoder = VideoEncoder()
        encoder.encode(config: EncodingConfig(targetFileSizeMB: 0.001, inputURL: source,
                                              outputURL: dir.file("out.mp4")))
        let result = try await encoder.waitForResult()

        guard case .failure(let message) = result else {
            Issue.record("Expected failure, got \(result)")
            return
        }
        #expect(message.contains("container overhead"))
    }

    /// cancel() must only raise the flag; the encoder reports its own final state
    /// (BatchQueue relies on this to keep sandbox access until the save is done).
    @Test("Cancel lets the encoder report its own final result")
    func cancelContract() async throws {
        let output = dir.file("out.mp4")
        let encoder = VideoEncoder()
        encoder.encode(config: EncodingConfig(targetFileSizeMB: 0.5, inputURL: source, outputURL: output))
        try await Task.sleep(for: .milliseconds(300))

        encoder.cancel()
        if case .done = encoder.state {
            Issue.record("cancel() set state synchronously")
        }

        switch try await encoder.waitForResult() {
        case .cancelled:
            #expect(!FileManager.default.fileExists(atPath: output.path))
        case .cancelledWithResult(let url, let sizeMB):
            #expect(url == output)
            #expect(sizeMB > 0)
            #expect(FileManager.default.fileExists(atPath: output.path))
        case let other:
            Issue.record("Expected a cancelled result, got \(other)")
        }
    }
}
