import CoreGraphics
import Testing
@testable import Quash

@Suite("Sizing model")
struct SizingTests {

    // MARK: Container overhead

    @Test("Container overhead matches the documented MP4 atom model")
    func containerOverheadVideoOnly() {
        // 60 s @ 30 fps: 1800 frames, 30 keyframes (60-frame GOP).
        // video = 4·1800 + 4·60 + 4·30 + 600 = 8160; total = (4096 + 8160) · 1.1
        let overhead = VideoEncoder.containerOverheadBytes(durationSeconds: 60, hasAudio: false, fps: 30)
        #expect(abs(overhead - 13_481.6) < 0.01)
    }

    @Test("Audio track adds its sample-table overhead")
    func containerOverheadWithAudio() {
        // audio packets = 44100/1024 · 60; audio = 4·packets + 4·60 + 600
        let overhead = VideoEncoder.containerOverheadBytes(durationSeconds: 60, hasAudio: true, fps: 30)
        #expect(abs(overhead - 25_775.13125) < 0.01)
    }

    @Test("Overhead grows with duration")
    func containerOverheadScales() {
        let short = VideoEncoder.containerOverheadBytes(durationSeconds: 10, hasAudio: true, fps: 30)
        let long  = VideoEncoder.containerOverheadBytes(durationSeconds: 600, hasAudio: true, fps: 30)
        #expect(long > short * 10)
    }

    // MARK: Audio budget

    /// (total stream bitrate, expected AAC bitrate). Audio gets ~20% of the
    /// budget, clamped to 64–160 kbps, snapped to 64/96/128/160.
    @Test("Audio bitrate snaps to standard AAC steps", arguments: [
        (200_000.0,     64_000.0),   // 40k → floor
        (399_000.0,     64_000.0),   // 79.8k → still 64k
        (400_000.0,     96_000.0),   // exactly 80k → next step
        (450_000.0,     96_000.0),
        (600_000.0,    128_000.0),
        (760_000.0,    160_000.0),
        (10_000_000.0, 160_000.0),   // capped
    ])
    func audioBitrateSteps(totalBps: Double, expected: Double) {
        let duration = 100.0
        let effectiveBytes = totalBps * duration / 8
        let bps = VideoEncoder.audioBps(effectiveBytes: effectiveBytes, durationSeconds: duration, hasAudio: true)
        #expect(bps == expected)
    }

    @Test("No audio track means no audio budget")
    func audioBitrateWithoutAudio() {
        #expect(VideoEncoder.audioBps(effectiveBytes: 10_000_000, durationSeconds: 60, hasAudio: false) == 0)
    }

    // MARK: Encode dimensions

    @Test("Encode dimensions are scaled, even, and at least 2", arguments: [
        (CGSize(width: 1920, height: 1080), 1.0,   1920, 1080),
        (CGSize(width: 1920, height: 1080), 0.5,    960,  540),
        (CGSize(width: 1281, height: 721),  1.0,   1280,  720),   // odd → rounded down
        (CGSize(width: 1920, height: 1080), 0.125,  240,  134),   // 135 → 134
        (CGSize(width: 3,    height: 3),    0.1,      2,    2),   // floor of 2
    ])
    func encodeDimensions(size: CGSize, scale: Double, width: Int, height: Int) {
        let dims = VideoEncoder.encodeDimensions(size, scale: scale)
        #expect(dims.width == width)
        #expect(dims.height == height)
    }
}
