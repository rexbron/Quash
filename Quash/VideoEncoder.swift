import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import Combine
import os.log

// MARK: - Logger

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Quash",
                         category: "VideoEncoder")

// MARK: - Encoding Configuration

struct EncodingConfig: Sendable {
    var targetFileSizeMB:      Double
    var inputURL:              URL
    var outputURL:             URL
    var allowResolutionReduce: Bool = true
}

// MARK: - Encoding Progress

struct EncodingProgress: Sendable {
    var framesEncoded: Int     = 0
    var totalFrames:   Int     = 0
    var elapsedSeconds: Double = 0
    var estimatedSecondsRemaining: Double? = nil
    var isHardwareAccelerated: Bool = false
    var passNumber:      Int    = 1
    var totalPasses:     Int    = 1
    var resolutionScale: Double = 1.0
    var currentFPS:      Double = 0

    var percentComplete: Double {
        guard totalFrames > 0 else { return 0 }
        return min(1, Double(framesEncoded) / Double(totalFrames))
    }
    var formattedElapsed:   String { fmt(elapsedSeconds) }
    var formattedRemaining: String { estimatedSecondsRemaining.map { fmt($0) } ?? "—" }

    private func fmt(_ s: Double) -> String {
        let t = Int(max(0, s)); let h = t/3600, m = (t%3600)/60, sec = t%60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                     : String(format: "%d:%02d", m, sec)
    }
}

// MARK: - Encoding Result

enum EncodingResult: Sendable {
    case success(outputURL: URL, finalSizeMB: Double, duration: Double, resolutionScale: Double)
    case failure(String)
    case cancelled
}

// MARK: - Cancel Flag

final class CancelFlag: @unchecked Sendable { var cancelled = false }

// MARK: - Pipeline Params

struct PipelineParams: Sendable {
    let config:          EncodingConfig
    let qualityQ:        Double   // VBR quality 0.0–1.0
    let audioBps:        Double   // AAC bitrate for this pass (always > 0 if source has audio)
    let naturalSize:     CGSize
    let resolutionScale: Double   // 1.0 = full, 0.5 = half linear dims
    let fpsInt:          Int
    let keyInterval:     Int      // opinionated: 60 frames
    let totalFrames:     Int
    let hwAvail:         Bool
    let cancelFlag:      CancelFlag
    let startDate:       Date
    let passNumber:      Int
    let totalPasses:     Int
}

// MARK: - APFS clone helper

/// Clones src to dst using the Darwin clonefile(2) syscall.
/// On APFS this is copy-on-write — instant and uses no extra disk space until
/// either file is modified. Falls back to a regular copy on non-APFS volumes.
@discardableResult
private func cloneFile(from src: URL, to dst: URL) -> Bool {
    // Verify source exists first
    guard FileManager.default.fileExists(atPath: src.path) else {
        log.error("cloneFile: source does not exist: \(src.lastPathComponent)")
        return false
    }
    let cloned = dst.withUnsafeFileSystemRepresentation { dstPath -> Bool in
        src.withUnsafeFileSystemRepresentation { srcPath -> Bool in
            guard let srcPath, let dstPath else { return false }
            let ret = Darwin.clonefile(srcPath, dstPath, 0)
            return ret == 0
        }
    }
    if cloned { return true }
    // clonefile failed (non-APFS or permissions) — fall back to regular copy
    log.info("clonefile unavailable — using regular copy for \(src.lastPathComponent)")
    do {
        try FileManager.default.copyItem(at: src, to: dst)
        return true
    } catch {
        log.error("cloneFile copy fallback failed: \(error.localizedDescription)")
        return false
    }
}

// MARK: - Encoder

@MainActor
final class VideoEncoder: ObservableObject {

    @Published var progress  = EncodingProgress()
    @Published var state: EncoderState = .idle
    @Published var hardwareAvailable = false

    enum EncoderState { case idle, probing, encoding, done(EncodingResult) }

    private var startDate: Date?
    private let cancelFlag = CancelFlag()

    // Opinionated constants
    private static let keyInterval     = 60    // 2s GOP at 30fps — good balance of seeking and compression
    private static let aacFloorBps     = 64_000.0  // AAC stereo minimum
    private static let aacMaxBps       = 160_000.0 // cap; above this is inaudible improvement

    init() { checkHardwareSupport() }

    // MARK: - Hardware probe

    private func checkHardwareSupport() {
        var session: VTCompressionSession?
        let ok = VTCompressionSessionCreate(
            allocator: nil, width: 1920, height: 1080,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        hardwareAvailable = (ok == noErr)
        if let s = session { VTCompressionSessionInvalidate(s) }
        log.info("Hardware HEVC: \(self.hardwareAvailable)")
    }

    // MARK: - Probe

    func probeAsset(_ url: URL) async throws
        -> (duration: Double, naturalSize: CGSize, frameRate: Double, estimatedBitrate: Double)
    {
        log.info("Probing: \(url.lastPathComponent)")
        let asset    = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let tracks   = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw EncoderError.noVideoTrack }
        let size      = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let fps       = try await track.load(.nominalFrameRate)
        let bps       = try await track.load(.estimatedDataRate)
        let displaySize: CGSize = abs(transform.a) < 0.001 && abs(transform.d) < 0.001
            ? CGSize(width: size.height, height: size.width) : size
        log.info("Probe — \(String(format:"%.2f",duration.seconds))s \(Int(displaySize.width))×\(Int(displaySize.height)) \(String(format:"%.2f",Double(fps)))fps \(Int(bps/1000))kbps")
        return (duration.seconds, displaySize, Double(fps), Double(bps))
    }

    // MARK: - Container overhead estimate

    /// Calculates bytes consumed by the MP4 container structure (not stream data).
    ///
    /// Per-track per-sample tables inside stbl:
    ///   stsz: 4 B/sample  — one entry per encoded frame or AAC packet
    ///   stco: 4 B/chunk   — roughly one chunk per second
    ///   stss: 4 B/keyframe (video only)
    ///   stts/stsc/fixed headers: ~600 B per track (nearly constant)
    ///
    /// Fixed atoms: ftyp, free, moov header, mvhd, udta/meta ~4 KB
    /// Safety margin: +10% to cover encoder metadata, GPS tags, cover art, etc.
    private static func containerOverheadBytes(durationSeconds: Double,
                                               hasAudio: Bool,
                                               fps: Double) -> Double {
        let fixedAtoms: Double = 4_096

        let videoFrames    = fps * durationSeconds
        let videoKeyframes = videoFrames / Double(keyInterval)
        let videoTrack     = 4 * videoFrames + 4 * durationSeconds + 4 * videoKeyframes + 600

        let audioPacketsPerSec = 44_100.0 / 1_024.0  // ~43 AAC packets/sec
        let audioPackets   = audioPacketsPerSec * durationSeconds
        let audioTrack     = hasAudio ? (4 * audioPackets + 4 * durationSeconds + 600) : 0

        let overhead = (fixedAtoms + videoTrack + audioTrack) * 1.10
        log.info("Container overhead: \(String(format:"%.1f",overhead/1024)) KB (video \(String(format:"%.1f",videoTrack/1024)) KB, audio \(String(format:"%.1f",audioTrack/1024)) KB, +10%%)")
        return overhead
    }

    // MARK: - Audio bitrate budget

    /// Returns the AAC bitrate to allocate for audio, snapped to a valid step.
    /// Audio always gets a share — it is never dropped.
    private static func audioBps(effectiveBytes: Double, durationSeconds: Double, hasAudio: Bool) -> Double {
        guard hasAudio else { return 0 }
        let totalBitrate = effectiveBytes * 8.0 / durationSeconds
        // Give audio up to 20% of total budget, capped at 160 kbps, floored at 64 kbps.
        let budget = min(aacMaxBps, max(aacFloorBps, totalBitrate * 0.20))
        // Snap to standard AAC steps
        switch budget {
        case ..<80_000:  return 64_000
        case ..<112_000: return 96_000
        case ..<144_000: return 128_000
        default:         return 160_000
        }
    }

    // MARK: - Encode

    func encode(config: EncodingConfig) async {
        log.info("━━━ Quash encode — target: \(String(format:"%.1f",config.targetFileSizeMB)) MB resReduce: \(config.allowResolutionReduce)")
        cancelFlag.cancelled = false
        state = .probing

        do {
            let (duration, naturalSize, fps, sourceBps) = try await probeAsset(config.inputURL)
            guard duration > 0 else { throw EncoderError.zeroDuration }

            let assetForAudio = AVURLAsset(url: config.inputURL)
            let hasAudio      = try await !assetForAudio.loadTracks(withMediaType: .audio).isEmpty
            log.info("Has audio: \(hasAudio)")

            let safeFPS     = fps > 0 ? fps : 30.0
            let fpsInt      = Int(safeFPS)
            let totalFrames = max(1, Int(duration * safeFPS))

            // Stream budget = target minus MP4 container overhead
            let targetBytes    = config.targetFileSizeMB * 1_000_000
            let overhead       = VideoEncoder.containerOverheadBytes(
                durationSeconds: duration, hasAudio: hasAudio, fps: safeFPS)
            let effectiveBytes = targetBytes - overhead
            log.info("Budget — target: \(String(format:"%.2f",config.targetFileSizeMB)) MB, streams: \(String(format:"%.2f",effectiveBytes/1_000_000)) MB, overhead: \(String(format:"%.1f",overhead/1024)) KB")

            // Audio gets a fixed slice; video VBR quality adjusts to fill the rest
            let fixedAudioBps = VideoEncoder.audioBps(
                effectiveBytes: effectiveBytes, durationSeconds: duration, hasAudio: hasAudio)

            // Initial quality estimate from compression ratio
            let audioBits       = fixedAudioBps * duration
            let videoBudget     = effectiveBytes - audioBits
            let compressionRatio = sourceBps > 0 ? (videoBudget * 8 / duration) / sourceBps : 0.5
            let initialQ        = min(0.85, max(0.30, 0.35 + compressionRatio * 0.5))

            log.info("Audio: \(Int(fixedAudioBps/1000)) kbps | Initial q: \(String(format:"%.3f",initialQ))")

            state     = .encoding
            startDate = Date()

            // ── Pass loop — Regula Falsi (Illinois variant) ──────────────────
            //
            // q→size is smooth and monotonic. Once we have both a measured undershoot
            // (q_lo, size_lo) and overshoot (q_hi, size_hi), linear interpolation
            // directly predicts the crossing:
            //
            //   q_next = q_lo + (target − size_lo) × (q_hi − q_lo) / (size_hi − size_lo)
            //
            // Illinois modification: when the same side is updated twice in a row,
            // halve that side's size estimate to prevent stagnation near a boundary.
            //
            // Before both bracket sides are established, proportional stepping
            // is used to get to the first crossing quickly.
            //
            // Phase progression: resScale 1.0 → 0.5 → 0.25 → 0.125
            // Each phase resets the bracket and gets maxPassesPerPhase fresh passes.
            // Early resolution drop: q ≤ 0.25 (quality floor) or last pass in phase

            var currentQ          = initialQ
            var currentResScale   = 1.0
            let maxPassesPerPhase = 3
            let maxPhases         = 4
            let hardCap           = effectiveBytes
            let softFloor         = effectiveBytes * 0.95
            var finalMB: Double   = 0
            var finalResScale     = 1.0
            var pass              = 0
            var passInPhase       = 0
            var phaseNumber       = 1

            // Regula Falsi bracket — nil until we have both an undershoot and overshoot
            var bracketLoQ:    Double? = nil;  var bracketLoSize: Double = 0
            var bracketHiQ:    Double? = nil;  var bracketHiSize: Double = 0
            var loStuckCount   = 0;            var hiStuckCount   = 0

            // Best undershoot for oscillation recovery
            var bestUndershootURL:   URL?   = nil
            var bestUndershootMB:    Double = 0
            var bestUndershootScale: Double = 1.0
            // When Regula Falsi predicts a good q at phase exhaustion, we allow
            // one bonus pass at that value. This flag prevents the gate from
            // treating the bonus pass itself as another exhausted phase.
            var inBonusPass = false

            while !cancelFlag.cancelled {

                // ── Pre-pass gate ─────────────────────────────────────────────
                // All conditions that should prevent the next encode are evaluated
                // HERE before incrementing pass counters or starting any work.
                // Runs as a loop so cascading resolution drops are handled cleanly
                // (e.g. q still below floor after first drop → drop again immediately).
                // Conditions that trigger a resolution drop (when allowResolutionReduce):
                //   a) currentQ ≤ 0.30 — quality floor; resolution is a better lever
                //   b) Phase budget exhausted (passInPhase ≥ maxPassesPerPhase) AND
                //      last result was an overshoot — q alone couldn't converge
                // If no more phases remain, break the outer loop.

                // ── Pre-pass gate ────────────────────────────────────────────
                let lastWasOvershoot  = finalMB * 1_000_000 > hardCap
                let phaseExhaustedNow = passInPhase >= maxPassesPerPhase && lastWasOvershoot

                if phaseExhaustedNow && bestUndershootMB > 0 && !inBonusPass {
                    // Phase is exhausted and we have a saved undershoot.
                    // If Regula Falsi has a full bracket, currentQ is a fresh
                    // interpolated prediction — run one bonus pass at that value.
                    // If it overshoots, the restore block will use the saved undershoot.
                    // If it undershoots or hits target, we keep it.
                    let hasBracket = bracketLoQ != nil && bracketHiQ != nil
                    if hasBracket {
                        inBonusPass = true
                        log.info("Pre-pass gate: bonus pass at q=\(String(format:"%.3f",currentQ)) (bracket lo=\(String(format:"%.3f",bracketLoQ!)) hi=\(String(format:"%.3f",bracketHiQ!)))")
                        // Don't break — fall through to encode the bonus pass
                    } else {
                        log.info("Pre-pass gate: phase exhausted, no bracket — restoring best undershoot \(String(format:"%.2f",bestUndershootMB/1_000_000)) MB")
                        break
                    }
                } else if inBonusPass {
                    // Bonus pass already ran — stop regardless of outcome.
                    // The restore block below the loop handles the result.
                    log.info("Pre-pass gate: bonus pass complete — exiting")
                    break
                }

                var droppedResolution = false
                // Skip resolution drop entirely during a bonus pass — the whole
                // point is to encode at the Regula Falsi predicted q first.
                while !inBonusPass && config.allowResolutionReduce && phaseNumber < maxPhases {
                    let phaseExhausted = passInPhase >= maxPassesPerPhase && lastWasOvershoot
                    // Scale q floor with resolution — lower q is less damaging at smaller
                    // pixel counts. Full res: 0.30, half: 0.15, quarter: 0.075 (min 0.10).
                    let resFloor = max(0.10, 0.30 * currentResScale)
                    let atFloor  = currentQ <= resFloor && lastWasOvershoot

                    guard atFloor || phaseExhausted else { break }

                    let qBefore = currentQ
                    currentResScale *= 0.5
                    phaseNumber     += 1
                    passInPhase      = 0   // will be 1 after increment below
                    bracketLoQ = nil; bracketHiQ = nil
                    bracketLoSize = 0; bracketHiSize = 0
                    loStuckCount  = 0; hiStuckCount  = 0

                    let refBytes     = finalMB > 0 ? finalMB * 1_000_000 : effectiveBytes * 3
                    let impliedTarget = effectiveBytes / 0.25
                    let sizeRatio    = impliedTarget / refBytes
                    currentQ         = min(0.95, max(0.31, qBefore * pow(sizeRatio, 0.5)))

                    let newW = Int(naturalSize.width  * currentResScale)
                    let newH = Int(naturalSize.height * currentResScale)
                    log.info("Pre-pass gate: \(atFloor ? "q at floor" : "phase exhausted") → \(newW)×\(newH) scale=\(String(format:"%.3f",currentResScale)) q \(String(format:"%.3f",qBefore)) → \(String(format:"%.3f",currentQ))")
                    droppedResolution = true
                }

                // No resolution reduction configured and phase exhausted — stop.
                // Exception: if we are in the bonus pass, fall through to the encode.
                if !inBonusPass && !droppedResolution && passInPhase >= maxPassesPerPhase && lastWasOvershoot {
                    break
                }

                pass        += 1
                passInPhase += 1
                let totalPasses = maxPassesPerPhase * phaseNumber

                log.info("━━ Pass \(pass) [phase \(phaseNumber)/\(maxPhases) pass \(passInPhase)/\(maxPassesPerPhase)] q=\(String(format:"%.3f",currentQ)) resScale=\(String(format:"%.2f",currentResScale))")

                progress = EncodingProgress(
                    framesEncoded: 0, totalFrames: totalFrames,
                    elapsedSeconds: Date().timeIntervalSince(startDate!),
                    isHardwareAccelerated: hardwareAvailable,
                    passNumber: pass, totalPasses: totalPasses,
                    resolutionScale: currentResScale
                )

                let passStartDate = Date()
                let params = PipelineParams(
                    config:          config,
                    qualityQ:        currentQ,
                    audioBps:        fixedAudioBps,
                    naturalSize:     naturalSize,
                    resolutionScale: currentResScale,
                    fpsInt:          fpsInt,
                    keyInterval:     VideoEncoder.keyInterval,
                    totalFrames:     totalFrames,
                    hwAvail:         hardwareAvailable,
                    cancelFlag:      cancelFlag,
                    startDate:       passStartDate,
                    passNumber:      pass,
                    totalPasses:     totalPasses
                )

                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    Task.detached(priority: .userInitiated) {
                        do {
                            try await VideoEncoder.runPipeline(params: params) { p in
                                Task { @MainActor [weak self] in self?.progress = p }
                            }
                            cont.resume()
                        } catch {
                            cont.resume(throwing: error)
                        }
                    }
                }

                if cancelFlag.cancelled { break }

                let attrs       = try FileManager.default.attributesOfItem(atPath: config.outputURL.path)
                let actualBytes = Double((attrs[.size] as? Int64) ?? 0)
                finalMB         = actualBytes / 1_000_000
                finalResScale   = currentResScale
                let pct         = ((actualBytes / targetBytes) - 1.0) * 100
                log.info("Pass \(pass) — actual: \(String(format:"%.2f",finalMB)) MB target: \(String(format:"%.2f",config.targetFileSizeMB)) MB (\(String(format:"%+.1f",pct))%)")

                // Save best undershoot for oscillation recovery.
                // Use a fixed temp name (not per-pass) so we never leave orphan files.
                if actualBytes <= hardCap && actualBytes > bestUndershootMB {
                    // Use the app's tmp directory — the sandbox always grants write
                    // access here, unlike sibling paths next to the user's chosen file.
                    let tmpURL = AppDelegate.tmpBestURL
                    try? FileManager.default.removeItem(at: tmpURL)
                    let saved = cloneFile(from: config.outputURL, to: tmpURL)
                    if saved {
                        bestUndershootURL   = tmpURL
                        bestUndershootMB    = actualBytes
                        bestUndershootScale = currentResScale
                        log.info("Saved best undershoot: \(String(format:"%.2f",actualBytes/1_000_000)) MB")
                    } else {
                        log.warning("Could not save undershoot — oscillation recovery unavailable for this pass")
                    }
                }

                // ── Success ──────────────────────────────────────────────────
                if actualBytes <= hardCap && actualBytes >= softFloor {
                    log.info("✓ Within budget after pass \(pass)")
                    if let tmp = bestUndershootURL { try? FileManager.default.removeItem(at: tmp) }
                    break
                }

                // ── Regula Falsi q update ─────────────────────────────────────
                // Once we have both bracket sides, interpolate directly to the target.
                // Before a full bracket exists, use proportional correction — but
                // apply the FULL ratio in both directions (no sqrt damping).
                // Damping was conservative and caused slow convergence on long undershoot
                // runs where no overshoot bracket side has been established yet.
                //
                // Stall detection: if output size didn't change from the previous pass
                // (encoder quantisation plateau), double the q step to break out.
                let isOvershoot = actualBytes > hardCap

                // Stall: same file size as last pass — encoder isn't responding to
                // small q changes at this resolution/content. Apply a 2× step multiplier.
                let stalled = abs(actualBytes - finalMB * 1_000_000) < 50_000 && passInPhase > 1
                let stallMultiplier: Double = stalled ? 2.0 : 1.0
                if stalled { log.info("Stall detected — doubling q step") }

                if isOvershoot {
                    if bracketHiQ != nil && bracketLoQ != nil {
                        hiStuckCount += 1; loStuckCount = 0
                        if hiStuckCount >= 2 { bracketLoSize *= 0.5 }
                    }
                    bracketHiQ = currentQ; bracketHiSize = actualBytes
                } else {
                    if bracketLoQ != nil && bracketHiQ != nil {
                        loStuckCount += 1; hiStuckCount = 0
                        if loStuckCount >= 2 { bracketHiSize *= 0.5 }
                    }
                    bracketLoQ = currentQ; bracketLoSize = actualBytes
                }

                if let loQ = bracketLoQ, let hiQ = bracketHiQ, bracketHiSize > bracketLoSize {
                    // Full bracket — Regula Falsi interpolation (stall multiplier still applied)
                    let t      = (hardCap - bracketLoSize) / (bracketHiSize - bracketLoSize)
                    let interp = loQ + t * (hiQ - loQ)
                    let nextQ  = min(hiQ - 0.005, max(loQ + 0.005, interp))
                    log.info("Regula Falsi: lo=(\(String(format:"%.3f",loQ)) \(String(format:"%.2f",bracketLoSize/1_000_000))MB) hi=(\(String(format:"%.3f",hiQ)) \(String(format:"%.2f",bracketHiSize/1_000_000))MB) → q=\(String(format:"%.3f",nextQ))")
                    currentQ = nextQ
                } else {
                    // One-sided only — full proportional correction, no damping.
                    // Undershoot damping (sqrt) was the cause of 5+ pass convergence;
                    // the hard cap is protected by the bestUndershoot restore mechanism.
                    let sizeRatio = effectiveBytes / actualBytes
                    let rawStep   = currentQ * sizeRatio * stallMultiplier
                    let nextQ     = isOvershoot
                        ? max(0.10, rawStep)
                        : min(0.95, rawStep)
                    log.info("Proportional (\(isOvershoot ? "over" : "under")\(stalled ? " stalled" : "")): q \(String(format:"%.3f",currentQ)) → \(String(format:"%.3f",nextQ))")
                    currentQ = nextQ
                }
            }
            if cancelFlag.cancelled {
                try? FileManager.default.removeItem(at: config.outputURL)
                if let tmp = bestUndershootURL { try? FileManager.default.removeItem(at: tmp) }
                state = .done(.cancelled)
                return
            }

            // If the final pass overshot the hard cap, restore the best undershoot.
            let currentOutputExists = FileManager.default.fileExists(atPath: config.outputURL.path)
            let currentFinalBytes: Double
            if currentOutputExists {
                let a = try FileManager.default.attributesOfItem(atPath: config.outputURL.path)
                currentFinalBytes = Double((a[.size] as? Int64) ?? 0)
            } else {
                currentFinalBytes = Double.infinity
            }

            if currentFinalBytes > targetBytes, let tmp = bestUndershootURL,
               FileManager.default.fileExists(atPath: tmp.path) {
                try? FileManager.default.removeItem(at: config.outputURL)
                let restored = cloneFile(from: tmp, to: config.outputURL)
                try? FileManager.default.removeItem(at: tmp)
                if restored {
                    finalMB       = bestUndershootMB / 1_000_000
                    finalResScale = bestUndershootScale
                    log.info("Restored best undershoot: \(String(format:"%.2f",finalMB)) MB")
                } else {
                    log.error("Failed to restore best undershoot — output may be missing")
                }
            } else if let tmp = bestUndershootURL {
                try? FileManager.default.removeItem(at: tmp)
            }

            guard FileManager.default.fileExists(atPath: config.outputURL.path) else {
                throw EncoderError.outputMissing
            }

            // Re-measure from disk — definitive size after moov is fully written
            let finalAttrs  = try FileManager.default.attributesOfItem(atPath: config.outputURL.path)
            let finalOnDisk = Double((finalAttrs[.size] as? Int64) ?? 0) / 1_000_000
            let wallTime    = Date().timeIntervalSince(startDate!)
            log.info("━━━ Done — on-disk: \(String(format:"%.2f",finalOnDisk)) MB in \(String(format:"%.1f",wallTime))s (target: \(String(format:"%.2f",config.targetFileSizeMB)) MB)")
            if finalOnDisk > config.targetFileSizeMB {
                log.warning("⚠️ \(String(format:"%.2f",finalOnDisk)) MB exceeds target \(String(format:"%.2f",config.targetFileSizeMB)) MB")
            }
            state = .done(.success(outputURL: config.outputURL,
                                   finalSizeMB: finalOnDisk, duration: wallTime,
                                   resolutionScale: finalResScale))
        } catch {
            log.error("Encode failed: \(error.localizedDescription)")
            state = .done(.failure(error.localizedDescription))
        }
    }

    // MARK: - Cancel

    func cancel() {
        log.info("Cancel requested")
        cancelFlag.cancelled = true
        state = .done(.cancelled)
    }

    // MARK: - Pipeline

    private static func runPipeline(
        params: PipelineParams,
        onProgress: @Sendable @escaping (EncodingProgress) -> Void
    ) async throws {

        let encodeW = max(2, Int(params.naturalSize.width  * params.resolutionScale))
        let encodeH = max(2, Int(params.naturalSize.height * params.resolutionScale))
        let finalW  = encodeW % 2 == 0 ? encodeW : encodeW - 1
        let finalH  = encodeH % 2 == 0 ? encodeH : encodeH - 1

        log.info("[Pass \(params.passNumber)] \(finalW)×\(finalH) q=\(String(format:"%.3f",params.qualityQ)) audio=\(Int(params.audioBps/1000))kbps hw=\(params.hwAvail)")

        let asset = AVURLAsset(url: params.config.inputURL)

        // ── Reader ───────────────────────────────────────────────────────────
        let reader      = try AVAssetReader(asset: asset)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw EncoderError.noVideoTrack }

        let readerVideo = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String:
                                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        readerVideo.alwaysCopiesSampleData = false
        reader.add(readerVideo)

        // Audio: always encode if present — never dropped
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        var readerAudio: AVAssetReaderTrackOutput? = nil
        var srcChannels    = 2
        var srcSampleRate  = 44_100.0

        if let audioTrack = audioTracks.first {
            let fmtDescs = try await audioTrack.load(.formatDescriptions)
            if let fmt = fmtDescs.first {
                let asbd      = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee
                srcChannels   = Int(asbd?.mChannelsPerFrame ?? 2)
                srcSampleRate = asbd?.mSampleRate ?? 44_100
            }
            log.info("[Pass \(params.passNumber)] Source audio: \(srcChannels)ch @ \(Int(srcSampleRate))Hz")
            let ao = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey:             kAudioFormatLinearPCM,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey:     false,
                AVLinearPCMBitDepthKey:    16,
            ])
            ao.alwaysCopiesSampleData = false
            reader.add(ao)
            readerAudio = ao
        }

        // ── Writer ───────────────────────────────────────────────────────────
        try? FileManager.default.removeItem(at: params.config.outputURL)
        let writer = try AVAssetWriter(outputURL: params.config.outputURL, fileType: .mp4)

        // VBR quality mode: encoder decides bits-per-frame to meet perceptual quality target.
        // B-frames enabled so the encoder can redistribute bits across the GOP freely.
        var compressionProps: [String: Any] = [
            kVTCompressionPropertyKey_Quality as String: params.qualityQ,
            AVVideoMaxKeyFrameIntervalKey:               params.keyInterval,
            AVVideoExpectedSourceFrameRateKey:           params.fpsInt,
            AVVideoAllowFrameReorderingKey:              true,
        ]
        if params.hwAvail {
            compressionProps[kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder as String] = true
        }

        let writerVideo = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey:                 AVVideoCodecType.hevc,
            AVVideoWidthKey:                 finalW,
            AVVideoHeightKey:                finalH,
            AVVideoCompressionPropertiesKey: compressionProps,
        ])
        writerVideo.expectsMediaDataInRealTime = false
        writerVideo.transform = try await videoTrack.load(.preferredTransform)
        writer.add(writerVideo)

        var writerAudio: AVAssetWriterInput? = nil
        if readerAudio != nil {
            let outChannels   = min(srcChannels, 2)
            let outSampleRate = srcSampleRate >= 44_100 ? 44_100.0 : 22_050.0
            let safeBps       = max(params.audioBps, outChannels == 1 ? 32_000 : VideoEncoder.aacFloorBps)
            log.info("[Pass \(params.passNumber)] Audio out: \(Int(safeBps/1000))kbps \(outChannels)ch @ \(Int(outSampleRate))Hz")
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey:         kAudioFormatMPEG4AAC,
                AVEncoderBitRateKey:   Int(safeBps),
                AVSampleRateKey:       outSampleRate,
                AVNumberOfChannelsKey: outChannels,
            ])
            ai.expectsMediaDataInRealTime = false
            writer.add(ai)
            writerAudio = ai
        }

        // ── Start ────────────────────────────────────────────────────────────
        guard reader.startReading() else {
            log.error("[Pass \(params.passNumber)] reader.startReading failed: \(reader.error?.localizedDescription ?? "?")")
            throw reader.error ?? EncoderError.exportSessionFailed
        }
        guard writer.startWriting() else {
            log.error("[Pass \(params.passNumber)] writer.startWriting failed: \(writer.error?.localizedDescription ?? "?")")
            throw writer.error ?? EncoderError.exportSessionFailed
        }
        writer.startSession(atSourceTime: .zero)
        log.info("[Pass \(params.passNumber)] Pumping…")

        // ── Pump ─────────────────────────────────────────────────────────────
        var frames    = 0
        var videoDone = false
        var audioDone = (readerAudio == nil)

        while !videoDone || !audioDone {
            if params.cancelFlag.cancelled {
                log.info("[Pass \(params.passNumber)] Cancelled at frame \(frames)")
                if !videoDone { writerVideo.markAsFinished() }
                if !audioDone { writerAudio?.markAsFinished() }
                writer.cancelWriting(); reader.cancelReading()
                return
            }

            if !videoDone && writerVideo.isReadyForMoreMediaData {
                if let sample = readerVideo.copyNextSampleBuffer() {
                    if !writerVideo.append(sample) {
                        log.error("[Pass \(params.passNumber)] Video append failed @ \(frames): \(writer.error?.localizedDescription ?? "?")")
                    }
                    frames += 1
                    if frames % 10 == 0 {
                        let pct     = min(1.0, Double(frames) / Double(params.totalFrames))
                        let elapsed = Date().timeIntervalSince(params.startDate)
                        let eta: Double? = pct > 0.02 ? elapsed / pct * (1 - pct) : nil
                        let fps     = elapsed > 0 ? Double(frames) / elapsed : 0
                        onProgress(EncodingProgress(
                            framesEncoded: frames, totalFrames: params.totalFrames,
                            elapsedSeconds: elapsed, estimatedSecondsRemaining: eta,
                            isHardwareAccelerated: params.hwAvail,
                            passNumber: params.passNumber, totalPasses: params.totalPasses,
                            resolutionScale: params.resolutionScale,
                            currentFPS: fps
                        ))
                    }
                    if frames % 100 == 0 {
                        let e      = Date().timeIntervalSince(params.startDate)
                        let fpsStr = String(format: "%.1f", e > 0 ? Double(frames) / e : 0)
                        log.debug("[Pass \(params.passNumber)] Frame \(frames)/\(params.totalFrames) @ \(fpsStr) fps")
                    }
                } else {
                    log.info("[Pass \(params.passNumber)] Video drained at frame \(frames)")
                    writerVideo.markAsFinished(); videoDone = true
                }
            }

            if !audioDone, let ra = readerAudio, let wa = writerAudio {
                if wa.isReadyForMoreMediaData {
                    if let sample = ra.copyNextSampleBuffer() {
                        if !wa.append(sample) {
                            log.error("[Pass \(params.passNumber)] Audio append failed: \(writer.error?.localizedDescription ?? "?")")
                        }
                    } else {
                        log.info("[Pass \(params.passNumber)] Audio drained")
                        wa.markAsFinished(); audioDone = true
                    }
                }
            }

            if !videoDone && !writerVideo.isReadyForMoreMediaData &&
               !audioDone && !(writerAudio?.isReadyForMoreMediaData ?? true) {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        if let err = reader.error {
            log.error("[Pass \(params.passNumber)] Reader error: \(err.localizedDescription)")
        }

        log.info("[Pass \(params.passNumber)] Finishing writer…")
        await writer.finishWriting()
        if let err = writer.error {
            log.error("[Pass \(params.passNumber)] finishWriting error: \(err.localizedDescription)")
            throw err
        }
        if let err = reader.error {
            log.error("[Pass \(params.passNumber)] Reader error post-finish: \(err.localizedDescription)")
            throw err
        }
        log.info("[Pass \(params.passNumber)] ✓ Complete")
    }
}

// MARK: - Errors

enum EncoderError: LocalizedError {
    case noVideoTrack, zeroDuration, exportSessionFailed, outputMissing

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:        return "The file contains no video track."
        case .zeroDuration:        return "Video duration is zero or unreadable."
        case .exportSessionFailed: return "Could not create the encoding pipeline."
        case .outputMissing:       return "Output file could not be written — check available disk space and permissions."
        }
    }
}
