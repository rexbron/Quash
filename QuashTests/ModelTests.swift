import Foundation
import Testing
@testable import Quash

@Suite("EncodingProgress")
struct EncodingProgressTests {

    @Test("Clock formatting", arguments: [
        (0.0,    "0:00"),
        (59.9,   "0:59"),
        (61.0,   "1:01"),
        (3600.0, "1:00:00"),
        (3725.0, "1:02:05"),
        (-5.0,   "0:00"),
    ])
    func formatClock(seconds: Double, expected: String) {
        #expect(EncodingProgress.formatClock(seconds) == expected)
    }

    @Test("Percent complete is clamped and safe with no frames")
    func percentComplete() {
        #expect(EncodingProgress(framesEncoded: 5, totalFrames: 0).percentComplete == 0)
        #expect(EncodingProgress(framesEncoded: 50, totalFrames: 100).percentComplete == 0.5)
        #expect(EncodingProgress(framesEncoded: 150, totalFrames: 100).percentComplete == 1)
    }

    @Test("Remaining time shows a dash when unknown")
    func formattedRemaining() {
        #expect(EncodingProgress().formattedRemaining == "—")
        #expect(EncodingProgress(estimatedSecondsRemaining: 90).formattedRemaining == "1:30")
    }
}

@Suite("EncoderError")
struct EncoderErrorTests {

    @Test("Audio error explains the minimum and suggests a target")
    func audioMessage() throws {
        let error = EncoderError.targetTooSmallForAudio(targetMB: 0.5, minimumMB: 1.2, durationSeconds: 125)
        let message = try #require(error.errorDescription)
        #expect(message.contains("2m 5s"))
        #expect(message.contains("1.2 MB"))
        #expect(message.contains("at least 2 MB"))   // ceil(1.2 · 1.5)
    }

    @Test("Container error reports the overhead")
    func containerMessage() throws {
        let error = EncoderError.targetTooSmallForContainer(targetMB: 0.001, overheadMB: 0.02)
        let message = try #require(error.errorDescription)
        #expect(message.contains("0.02 MB"))
    }

    @Test("Over-target error gives both sizes and asks for a report")
    func overTargetMessage() throws {
        let message = try #require(EncoderError.outputOverTarget(targetMB: 1, actualMB: 11.69).errorDescription)
        #expect(message.contains("11.69 MB"))
        #expect(message.contains("1.00 MB"))
        #expect(message.contains("report"))
    }

    @Test("Unreachable-target error gives the smallest size and suggests a fix")
    func unreachableMessage() throws {
        let off = try #require(EncoderError.targetUnreachable(targetMB: 1, smallestMB: 1.5, resolutionReduced: false).errorDescription)
        #expect(off.contains("1.50 MB"))
        #expect(off.contains("Reduce Resolution"))
        let on = try #require(EncoderError.targetUnreachable(targetMB: 1, smallestMB: 1.5, resolutionReduced: true).errorDescription)
        #expect(!on.contains("Reduce Resolution"))
    }
}
