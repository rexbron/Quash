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

    /// Requiring hardware makes VideoToolbox fail rather than silently fall back,
    /// so a pass here proves the hardware encoder was used.
    @Test("Hardware encoder: output is HEVC, under the target size, and the same length",
          .enabled(if: EncoderSupport.hardwareHEVCAvailable, "This Mac has no hardware HEVC encoder"))
    func hitsTargetSizeHardware() async throws {
        try await expectHitsTargetSize(using: .requireHardware)
    }

    /// The fallback for Macs (or VMs) without a hardware encoder. Forcing software
    /// also checks that the software encoder honours the Quality setting the size
    /// search depends on.
    @Test("Software encoder: output is HEVC, under the target size, and the same length")
    func hitsTargetSizeSoftware() async throws {
        try await expectHitsTargetSize(using: .software)
    }

    private func expectHitsTargetSize(using preference: EncoderPreference) async throws {
        let sourceBytes = try #require(EncoderSupport.fileSize(source))
        let targetMB = Double(sourceBytes) * 0.4 / 1_000_000
        let output = dir.file("out.mp4")

        let encoder = VideoEncoder()
        encoder.encode(config: EncodingConfig(targetFileSizeMB: targetMB, inputURL: source,
                                              outputURL: output, encoder: preference))
        let result = try await encoder.waitForResult()
        #expect(encoder.progress.isHardwareAccelerated == preference.usesHardware)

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

    /// Long enough (240 frames) for the every-100-frames early-abort check to read the
    /// work file mid-pass. That read used to leave a stale cached size behind, so the
    /// pass was mis-measured and the output overshot the target.
    @Test("A clip long enough for the early-abort check still lands under the target")
    func longerClipHitsTarget() async throws {
        let longSource = dir.file("long.mov")
        try await TestMedia.makeClip(at: longSource, seconds: 8)
        let sourceBytes = try #require(EncoderSupport.fileSize(longSource))
        let targetMB = Double(sourceBytes) * 0.3 / 1_000_000
        let output = dir.file("long_out.mp4")

        let encoder = VideoEncoder()
        encoder.encode(config: EncodingConfig(targetFileSizeMB: targetMB, inputURL: longSource, outputURL: output))
        let result = try await encoder.waitForResult()

        guard case .success(_, let sizeMB, _, _) = result else {
            Issue.record("Expected success, got \(result)")
            return
        }
        let onDisk = Double(try #require(EncoderSupport.fileSize(output)))
        #expect(onDisk <= targetMB * 1_000_000, "on disk \(onDisk) B, target \(targetMB) MB")
        #expect(abs(sizeMB - onDisk / 1_000_000) < 0.001)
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

    /// The test clip is noise, so even the lowest quality is far bigger than 20 KB.
    /// This used to fail with the misleading "check disk space" error.
    @Test("An unreachable target reports the smallest size achieved")
    func targetUnreachable() async throws {
        let output = dir.file("out.mp4")
        let encoder = VideoEncoder()
        encoder.encode(config: EncodingConfig(targetFileSizeMB: 0.02, inputURL: source, outputURL: output))
        let result = try await encoder.waitForResult()

        guard case .failure(let message) = result else {
            Issue.record("Expected failure, got \(result)")
            return
        }
        #expect(message.contains("can't be made as small"), "\(message)")
        #expect(!FileManager.default.fileExists(atPath: output.path))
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
