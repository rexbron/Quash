import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import Combine
import os.log

// MARK: - Encoding Configuration

struct EncodingConfig: Sendable {
    var targetFileSizeMB:      Double
    var inputURL:              URL
    var outputURL:             URL
    var allowResolutionReduce: Bool = false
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
    var currentQ:        Double = 0
    var audioBitrate:    Int    = 0
    var encodeWidth:     Int    = 0
    var encodeHeight:    Int    = 0
    var isCopying:       Bool   = false
    var copyProgress:    Double = 0

    nonisolated init(framesEncoded: Int = 0, totalFrames: Int = 0,
                     elapsedSeconds: Double = 0, estimatedSecondsRemaining: Double? = nil,
                     isHardwareAccelerated: Bool = false, passNumber: Int = 1,
                     totalPasses: Int = 1, resolutionScale: Double = 1.0, currentFPS: Double = 0,
                     currentQ: Double = 0, audioBitrate: Int = 0,
                     encodeWidth: Int = 0, encodeHeight: Int = 0,
                     isCopying: Bool = false, copyProgress: Double = 0) {
        self.framesEncoded = framesEncoded; self.totalFrames = totalFrames
        self.elapsedSeconds = elapsedSeconds; self.estimatedSecondsRemaining = estimatedSecondsRemaining
        self.isHardwareAccelerated = isHardwareAccelerated; self.passNumber = passNumber
        self.totalPasses = totalPasses; self.resolutionScale = resolutionScale; self.currentFPS = currentFPS
        self.currentQ = currentQ; self.audioBitrate = audioBitrate
        self.encodeWidth = encodeWidth; self.encodeHeight = encodeHeight
        self.isCopying = isCopying; self.copyProgress = copyProgress
    }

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
    case cancelledWithResult(outputURL: URL, sizeMB: Double)
}

// MARK: - Pipeline Params

struct PipelineParams: Sendable {
    let config:          EncodingConfig
    let outputURL:       URL      // local temp path for this pass's output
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
    let hardCap:         Double   // effective byte budget — abort early if projection exceeds this
    let abortInfo:       AbortInfo // written by pipeline if it aborted early
    let durationSeconds:  Double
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

    // Opinionated constants — nonisolated so _encodeBody can access without actor hop
    nonisolated static let keyInterval  = 60
    nonisolated static let aacFloorBps  = 64_000.0
    nonisolated static let aacMaxBps    = 160_000.0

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
        EncoderSupport.log.info("Hardware HEVC: \(self.hardwareAvailable)")
    }

    // MARK: - Probe

    func probeAsset(_ url: URL) async throws
        -> (duration: Double, naturalSize: CGSize, frameRate: Double, estimatedBitrate: Double)
    {
        EncoderSupport.log.info("Probing: \(url.lastPathComponent)")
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
        EncoderSupport.log.info("Probe — \(String(format:"%.2f",duration.seconds))s \(Int(displaySize.width))×\(Int(displaySize.height)) \(String(format:"%.2f",Double(fps)))fps \(Int(bps/1000))kbps")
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
    nonisolated static func containerOverheadBytes(durationSeconds: Double,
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
        EncoderSupport.log.info("Container overhead: \(String(format:"%.1f",overhead/1024)) KB (video \(String(format:"%.1f",videoTrack/1024)) KB, audio \(String(format:"%.1f",audioTrack/1024)) KB, +10%%)")
        return overhead
    }

    // MARK: - Audio bitrate budget

    /// Returns the AAC bitrate to allocate for audio, snapped to a valid step.
    /// Audio always gets a share — it is never dropped.
    nonisolated static func audioBps(effectiveBytes: Double, durationSeconds: Double, hasAudio: Bool) -> Double {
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

    func encode(config: EncodingConfig) {
        cancelFlag.cancelled = false
        state = .probing
        // Kick the entire encode body off the main actor immediately.
        // Only @Published writes hop back via Task { @MainActor in ... }.
        let flag = cancelFlag
        let hw = hardwareAvailable  // read on MainActor here, before detaching
        Task.detached(priority: .utility) { [weak self] in
            await self?._encodeBody(config: config, cancelFlag: flag, hwAvailable: hw)
        }
    }

    // All encoding work runs here — nonisolated so it never holds the main thread.
    // @Published writes use Task { @MainActor [weak self] in ... } fire-and-forget.
    nonisolated func _encodeBody(config: EncodingConfig, cancelFlag: CancelFlag, hwAvailable: Bool) async {
        EncoderSupport.log.info("━━━ Quash encode — target: \(String(format:"%.1f",config.targetFileSizeMB)) MB resReduce: \(config.allowResolutionReduce)")

        func publishState(_ s: VideoEncoder.EncoderState) {
            Task { @MainActor [weak self] in self?.state = s }
        }
        func publishProgress(_ p: EncodingProgress) {
            Task { @MainActor [weak self] in self?.progress = p }
        }

        do {
            let (duration, naturalSize, fps, sourceBps) = try await probeAsset(config.inputURL)
            guard duration > 0 else { throw EncoderError.zeroDuration }

            let assetForAudio = AVURLAsset(url: config.inputURL)
            let hasAudio      = try await !assetForAudio.loadTracks(withMediaType: .audio).isEmpty
            EncoderSupport.log.info("Has audio: \(hasAudio)")

            let safeFPS     = fps > 0 ? fps : 30.0
            let fpsInt      = Int(safeFPS)
            let totalFrames = max(1, Int(duration * safeFPS))

            // Stream budget = target minus MP4 container overhead
            let targetBytes    = config.targetFileSizeMB * 1_000_000
            let overhead       = VideoEncoder.containerOverheadBytes(
                durationSeconds: duration, hasAudio: hasAudio, fps: safeFPS)
            let effectiveBytes = targetBytes - overhead
            EncoderSupport.log.info("Budget — target: \(String(format:"%.2f",config.targetFileSizeMB)) MB, streams: \(String(format:"%.2f",effectiveBytes/1_000_000)) MB, overhead: \(String(format:"%.1f",overhead/1024)) KB")

            // ── Feasibility checks ───────────────────────────────────────────
            // Fail fast with a clear message rather than burning passes on an
            // encode that is mathematically impossible.

            // Check 1: container overhead alone exceeds the target
            if effectiveBytes <= 0 {
                throw EncoderError.targetTooSmallForContainer(
                    targetMB: config.targetFileSizeMB,
                    overheadMB: overhead / 1_000_000)
            }

            // Check 2: minimum audio stream exceeds the entire stream budget
            if hasAudio {
                let minAudioBytes = VideoEncoder.aacFloorBps * duration / 8.0
                if minAudioBytes >= effectiveBytes {
                    throw EncoderError.targetTooSmallForAudio(
                        targetMB:        config.targetFileSizeMB,
                        minimumMB:       (minAudioBytes + overhead) / 1_000_000,
                        durationSeconds: duration)
                }
            }

            // Audio gets a fixed slice; video VBR quality adjusts to fill the rest
            let fixedAudioBps = VideoEncoder.audioBps(
                effectiveBytes: effectiveBytes, durationSeconds: duration, hasAudio: hasAudio)

            // Initial quality estimate from compression ratio.
            // videoBudgetBytes = stream budget minus audio bytes.
            // compressionRatio = target video bitrate / source video bitrate.
            // A ratio of 1.0 means no compression needed → start near max quality.
            // A ratio near 0 means extreme compression → start at quality floor.
            // Formula: q = 0.30 + ratio^0.6 * 0.55, clamped [0.30, 0.85].
            // The power of 0.6 gives more resolution at low ratios where the
            // encoder needs the most guidance, and flattens at high ratios
            // where quality is less constrained.
            let audioBytes       = fixedAudioBps / 8.0 * duration
            let videoBudgetBytes = max(0, effectiveBytes - audioBytes)
            let targetVideoBps   = duration > 0 ? videoBudgetBytes * 8.0 / duration : 0
            let compressionRatio = sourceBps > 0 ? targetVideoBps / sourceBps : 0.5
            let initialQ         = min(0.85, max(0.30, 0.30 + pow(compressionRatio, 0.6) * 0.55))

            EncoderSupport.log.info("Audio: \(Int(fixedAudioBps/1000)) kbps | Initial q: \(String(format:"%.3f",initialQ))")

            publishState(.encoding)
            let startDate = Date()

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
            // Bracket is pre-seeded with virtual lo/hi bounds so interpolation
            // is used from the very first q update.
            //
            // Phase progression: resScale 1.0 → 0.5 → 0.25 → 0.125
            // Each phase resets the bracket and gets maxPassesPerPhase fresh passes.
            // Early resolution drop: q ≤ 0.25 (quality floor) or last pass in phase

            var currentQ          = initialQ
            var currentResScale   = 1.0
            let maxPassesPerPhase = 5
            let maxPhases         = 4
            let hardCap           = effectiveBytes
            let softFloor         = effectiveBytes * 0.95
            var finalMB: Double   = 0
            var finalResScale     = 1.0
            var pass              = 0
            var passInPhase       = 0
            var phaseNumber       = 1

            // Local temp URL — always on local storage regardless of output destination.
            // Avoids stuttering I/O when the user's chosen output path is a network drive.
            let localWorkURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("quash_work_\(UUID().uuidString).mp4")

            // Estimated size at q=1.0 (source quality), used to seed the hi bracket.
            let sourceSizeEstimate = max(hardCap * 3.0, sourceBps * duration / 8.0)

            // Regula Falsi bracket — pre-seeded with virtual bounds:
            //   lo: (qFloor=0.10, ~0 bytes)   — quality floor → negligible output
            //   hi: (1.0, sourceSizeEstimate)  — max quality  → ~source-sized output
            // This ensures interpolation is used from the very first q update,
            // avoiding proportional stepping which can jump to extreme q values.
            var bracketLoQ:    Double? = 0.10; var bracketLoSize: Double = 1.0
            var bracketHiQ:    Double? = 1.0;  var bracketHiSize: Double = sourceSizeEstimate
            var loStuckCount   = 0;            var hiStuckCount   = 0

            // Best undershoot for oscillation recovery
            var bestUndershootURL:   URL?   = nil
            var bestUndershootMB:    Double = 0
            var bestUndershootScale: Double = 1.0
            // Previous pass size for stall detection — distinct from finalMB
            // which is updated to actualBytes before the stall check runs.
            var prevPassBytes: Double = 0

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

                var droppedResolution = false
                while config.allowResolutionReduce && phaseNumber < maxPhases {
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
                    bracketLoQ = 0.10; bracketLoSize = 1.0
                    let scaledEst = sourceSizeEstimate * currentResScale * currentResScale
                    bracketHiQ = 1.0; bracketHiSize = max(hardCap * 3.0, scaledEst)
                    loStuckCount = 0; hiStuckCount = 0
                    prevPassBytes = 0  // reset so stall detection doesn't fire on first pass of new phase

                    let refBytes     = finalMB > 0 ? finalMB * 1_000_000 : effectiveBytes * 3
                    let impliedTarget = effectiveBytes / 0.25
                    let sizeRatio    = impliedTarget / refBytes
                    currentQ         = min(0.95, max(0.31, qBefore * pow(sizeRatio, 0.5)))

                    let newW = Int(naturalSize.width  * currentResScale)
                    let newH = Int(naturalSize.height * currentResScale)
                    EncoderSupport.log.info("Pre-pass gate: \(atFloor ? "q at floor" : "phase exhausted") → \(newW)×\(newH) scale=\(String(format:"%.3f",currentResScale)) q \(String(format:"%.3f",qBefore)) → \(String(format:"%.3f",currentQ))")
                    droppedResolution = true
                }

                // Exit conditions — checked before incrementing pass counters:
                // 1. Phase exhausted on overshoot (no resolution reduction available)
                // 2. q is at the ceiling (0.95) and output hasn't grown — the encoder
                //    is already at its perceptual maximum and more passes won't help.
                //    This is the "source is already small enough" case.
                // 3. Bracket converged — the q range is so narrow the encoder can't
                //    distinguish between lo and hi. Accept the best undershoot.
                // 4. Hard pass cap — safety valve against infinite loops.
                let qAtCeiling    = currentQ >= 0.95
                let stalledAtTop  = qAtCeiling && abs(finalMB * 1_000_000 - prevPassBytes) < 50_000 && passInPhase > 1
                let bracketWidth  = (bracketHiQ ?? 1.0) - (bracketLoQ ?? 0.0)
                let bracketConverged = bracketLoQ != nil && bracketHiQ != nil && bracketWidth < 0.008 && pass > 1
                if !droppedResolution {
                    if passInPhase >= maxPassesPerPhase && lastWasOvershoot { break }
                    if stalledAtTop {
                        EncoderSupport.log.info("Pre-pass gate: q at ceiling and stalled — source is smaller than target, accepting \(String(format:"%.2f",finalMB)) MB")
                        break
                    }
                    if bracketConverged {
                        EncoderSupport.log.info("Pre-pass gate: bracket converged (width \(String(format:"%.4f",bracketWidth))) — accepting best undershoot \(String(format:"%.2f",bestUndershootMB / 1_000_000)) MB")
                        break
                    }
                    if pass >= 8 {
                        EncoderSupport.log.info("Pre-pass gate: hard pass cap (\(pass)) — accepting best result")
                        break
                    }
                }

                pass        += 1
                passInPhase += 1
                let totalPasses = maxPassesPerPhase * phaseNumber

                EncoderSupport.log.info("━━ Pass \(pass) [phase \(phaseNumber)/\(maxPhases) pass \(passInPhase)/\(maxPassesPerPhase)] q=\(String(format:"%.3f",currentQ)) resScale=\(String(format:"%.2f",currentResScale))")

                // Publish pass-start progress off main actor
                let encW = max(2, Int(naturalSize.width  * currentResScale))
                let encH = max(2, Int(naturalSize.height * currentResScale))
                publishProgress(EncodingProgress(
                    framesEncoded: 0, totalFrames: totalFrames,
                    elapsedSeconds: Date().timeIntervalSince(startDate),
                    isHardwareAccelerated: hwAvailable,
                    passNumber: pass, totalPasses: totalPasses,
                    resolutionScale: currentResScale,
                    currentQ: currentQ,
                    audioBitrate: Int(fixedAudioBps / 1000),
                    encodeWidth: encW, encodeHeight: encH
                ))

                let passStartDate = Date()
                let abortInfo = AbortInfo()
                let params = PipelineParams(
                    config:          config,
                    outputURL:       localWorkURL,
                    qualityQ:        currentQ,
                    audioBps:        fixedAudioBps,
                    naturalSize:     naturalSize,
                    resolutionScale: currentResScale,
                    fpsInt:          fpsInt,
                    keyInterval:     VideoEncoder.keyInterval,
                    totalFrames:     totalFrames,
                    hwAvail:         hwAvailable,
                    cancelFlag:      cancelFlag,
                    startDate:       passStartDate,
                    passNumber:      pass,
                    totalPasses:     totalPasses,
                    hardCap:         hardCap,
                    abortInfo:       abortInfo,
                    durationSeconds: duration
                )

                // Run the pipeline on a background task at utility priority.
                // .userInitiated was waking the main thread too aggressively when the
                // app was backgrounded, causing beach balls. The encode is CPU-bound
                // and doesn't need to compete with UI updates for scheduling priority.
                // Progress updates hop to the main actor non-blockingly via Task.
                try await Task.detached(priority: .utility) {
                    try await VideoEncoder.runPipeline(params: params) { [weak self] p in
                        Task { @MainActor [weak self] in self?.progress = p }
                    }
                }.value

                if cancelFlag.cancelled { break }

                // When the pipeline aborts early, cancelWriting() removes the output
                // file — attributesOfItem would throw. Use the byte count recorded at
                // abort time and project the full size linearly instead.
                let actualBytes: Double
                let abort = abortInfo.read()
                if abort.abortedEarly && abort.framesAtAbort > 0 {
                    let encodedFraction = Double(abort.framesAtAbort) / Double(max(1, totalFrames))
                    let projected       = Double(abort.rawBytesAtAbort) / encodedFraction
                    EncoderSupport.log.info("Pass \(pass) — aborted at frame \(abort.framesAtAbort)/\(totalFrames) (\(String(format:"%.0f",encodedFraction*100))%%), raw=\(String(format:"%.2f",Double(abort.rawBytesAtAbort)/1_000_000))MB projected=\(String(format:"%.2f",projected/1_000_000))MB")
                    actualBytes = projected
                } else {
                    let attrs    = try FileManager.default.attributesOfItem(atPath: localWorkURL.path)
                    actualBytes  = Double((attrs[.size] as? Int64) ?? 0)
                }

                finalMB         = actualBytes / 1_000_000
                finalResScale   = currentResScale
                let pct         = ((actualBytes / targetBytes) - 1.0) * 100
                EncoderSupport.log.info("Pass \(pass) — actual: \(String(format:"%.2f",finalMB)) MB target: \(String(format:"%.2f",config.targetFileSizeMB)) MB (\(String(format:"%+.1f",pct))%)")

                // Save best undershoot for oscillation recovery.
                // Use a fixed temp name (not per-pass) so we never leave orphan files.
                if actualBytes <= hardCap && actualBytes > bestUndershootMB {
                    // Use the app's tmp directory — the sandbox always grants write
                    // access here, unlike sibling paths next to the user's chosen file.
                    let tmpURL = AppDelegate.tmpBestURL
                    try? FileManager.default.removeItem(at: tmpURL)
                    let saved = EncoderSupport.cloneFile(from: localWorkURL, to: tmpURL)
                    if saved {
                        bestUndershootURL   = tmpURL
                        bestUndershootMB    = actualBytes
                        bestUndershootScale = currentResScale
                        EncoderSupport.log.info("Saved best undershoot: \(String(format:"%.2f",actualBytes/1_000_000)) MB")
                    } else {
                        EncoderSupport.log.warning("Could not save undershoot — oscillation recovery unavailable for this pass")
                    }
                }

                // ── Success ──────────────────────────────────────────────────
                if actualBytes <= hardCap && actualBytes >= softFloor {
                    EncoderSupport.log.info("✓ Within budget after pass \(pass)")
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

                // Stall: encoder output size didn't meaningfully change from the PREVIOUS
                // pass. Compare against prevPassBytes — not finalMB which was just set to
                // actualBytes on this same pass and would always match.
                let stalled = passInPhase > 1 && abs(actualBytes - prevPassBytes) < 50_000
                let stallMultiplier: Double = stalled ? 2.0 : 1.0
                if stalled { EncoderSupport.log.info("Stall detected — doubling q step") }
                prevPassBytes = actualBytes   // record for next iteration

                // Update bracket — the side that just fired gets the new measurement.
                // Illinois modification: if the same side updates twice in a row AND
                // the other side's size estimate is still valid (halving won't invert
                // the bracket), halve it to pull interpolation away from stagnation.
                if isOvershoot {
                    hiStuckCount += 1; loStuckCount = 0
                    if hiStuckCount >= 2 {
                        let halved = bracketLoSize * 0.5
                        if halved < actualBytes { bracketLoSize = halved }  // only if bracket stays valid
                    }
                    bracketHiQ = currentQ; bracketHiSize = actualBytes
                } else {
                    loStuckCount += 1; hiStuckCount = 0
                    if loStuckCount >= 2, let hiSize = bracketHiQ != nil ? bracketHiSize : nil {
                        let halved = hiSize * 0.5
                        if halved > actualBytes { bracketHiSize = halved }  // only if bracket stays valid
                    }
                    bracketLoQ = currentQ; bracketLoSize = actualBytes
                }

                if let loQ = bracketLoQ, let hiQ = bracketHiQ, bracketHiSize > bracketLoSize {
                    let t      = (hardCap - bracketLoSize) / (bracketHiSize - bracketLoSize)
                    let interp = loQ + t * (hiQ - loQ)
                    // Guard band: keep prediction away from bracket edges to avoid
                    // reproducing a known result. Scales with bracket width (5% of
                    // range, min 0.001) so narrow brackets aren't trapped.
                    let guard_ = max(0.001, (hiQ - loQ) * 0.05)
                    let nextQ  = min(hiQ - guard_, max(loQ + guard_, interp))
                    EncoderSupport.log.info("Regula Falsi: lo=(\(String(format:"%.3f",loQ)) \(String(format:"%.2f",bracketLoSize/1_000_000))MB) hi=(\(String(format:"%.3f",hiQ)) \(String(format:"%.2f",bracketHiSize/1_000_000))MB) → q=\(String(format:"%.3f",nextQ))")
                    currentQ = nextQ
                } else {
                    // No valid bracket yet — proportional step toward target
                    let sizeRatio = effectiveBytes / actualBytes
                    let rawStep   = currentQ * sizeRatio * stallMultiplier
                    let nextQ = min(0.95, max(0.10, rawStep))
                    EncoderSupport.log.info("Proportional (\(isOvershoot ? "over" : "under")\(stalled ? " stalled" : "")): q \(String(format:"%.3f",currentQ)) → \(String(format:"%.3f",nextQ))")
                    currentQ = nextQ
                }
            }
            if cancelFlag.cancelled {
                try? FileManager.default.removeItem(at: localWorkURL)
                if let tmp = bestUndershootURL, FileManager.default.fileExists(atPath: tmp.path) {
                    // Save the best partial result to the user's chosen destination
                    try? FileManager.default.removeItem(at: config.outputURL)
                    let savedMB = bestUndershootMB / 1_000_000
                    do {
                        try EncoderSupport.copyFile(from: tmp, to: config.outputURL)
                        try? FileManager.default.removeItem(at: tmp)
                        EncoderSupport.log.info("Cancel: saved best undershoot \(String(format:"%.2f",savedMB)) MB to destination")
                        publishState(.done(.cancelledWithResult(outputURL: config.outputURL, sizeMB: savedMB)))
                    } catch {
                        try? FileManager.default.removeItem(at: tmp)
                        EncoderSupport.log.error("Cancel: failed to save undershoot — \(error.localizedDescription)")
                        publishState(.done(.cancelled))
                    }
                } else {
                    if let tmp = bestUndershootURL { try? FileManager.default.removeItem(at: tmp) }
                    publishState(.done(.cancelled))
                }
                return
            }

            // If the final pass overshot the hard cap, restore the best undershoot.
            let currentWorkExists = FileManager.default.fileExists(atPath: localWorkURL.path)
            let currentFinalBytes: Double
            if currentWorkExists {
                let a = try FileManager.default.attributesOfItem(atPath: localWorkURL.path)
                currentFinalBytes = Double((a[.size] as? Int64) ?? 0)
            } else {
                currentFinalBytes = Double.infinity
            }

            if currentFinalBytes > targetBytes, let tmp = bestUndershootURL,
               FileManager.default.fileExists(atPath: tmp.path) {
                try? FileManager.default.removeItem(at: localWorkURL)
                let restored = EncoderSupport.cloneFile(from: tmp, to: localWorkURL)
                try? FileManager.default.removeItem(at: tmp)
                if restored {
                    finalMB       = bestUndershootMB / 1_000_000
                    finalResScale = bestUndershootScale
                    EncoderSupport.log.info("Restored best undershoot: \(String(format:"%.2f",finalMB)) MB")
                } else {
                    EncoderSupport.log.error("Failed to restore best undershoot — output may be missing")
                }
            } else if let tmp = bestUndershootURL {
                try? FileManager.default.removeItem(at: tmp)
            }

            guard FileManager.default.fileExists(atPath: localWorkURL.path) else {
                throw EncoderError.outputMissing
            }

            // ── Copy local work file to final destination ────────────────────
            // The work file is always on local storage; the destination may be a
            // network drive. We copy here once, after all encoding is done, so
            // AVAssetWriter never has to deal with network I/O.
            EncoderSupport.log.info("Copying result to destination…")
            publishProgress(EncodingProgress(
                elapsedSeconds: Date().timeIntervalSince(startDate),
                isHardwareAccelerated: hwAvailable,
                isCopying: true, copyProgress: 0
            ))
            try EncoderSupport.copyFile(from: localWorkURL, to: config.outputURL) { pct in
                publishProgress(EncodingProgress(
                    elapsedSeconds: Date().timeIntervalSince(startDate),
                    isHardwareAccelerated: hwAvailable,
                    isCopying: true, copyProgress: pct
                ))
            }
            try? FileManager.default.removeItem(at: localWorkURL)

            // Re-measure from disk — definitive size after moov is fully written
            let finalAttrs  = try FileManager.default.attributesOfItem(atPath: config.outputURL.path)
            let finalOnDisk = Double((finalAttrs[.size] as? Int64) ?? 0) / 1_000_000
            let wallTime    = Date().timeIntervalSince(startDate)
            EncoderSupport.log.info("━━━ Done — on-disk: \(String(format:"%.2f",finalOnDisk)) MB in \(String(format:"%.1f",wallTime))s (target: \(String(format:"%.2f",config.targetFileSizeMB)) MB)")
            if finalOnDisk > config.targetFileSizeMB {
                EncoderSupport.log.warning("⚠️ \(String(format:"%.2f",finalOnDisk)) MB exceeds target \(String(format:"%.2f",config.targetFileSizeMB)) MB")
            }
            publishState(.done(.success(outputURL: config.outputURL,
                                          finalSizeMB: finalOnDisk, duration: wallTime,
                                          resolutionScale: finalResScale)))
        } catch {
            EncoderSupport.log.error("Encode failed: \(error.localizedDescription)")
            publishState(.done(.failure(error.localizedDescription)))
        }
    }

    // MARK: - Cancel

    func cancel() {
        EncoderSupport.log.info("Cancel requested")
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

        EncoderSupport.log.info("[Pass \(params.passNumber)] \(finalW)×\(finalH) q=\(String(format:"%.3f",params.qualityQ)) audio=\(Int(params.audioBps/1000))kbps hw=\(params.hwAvail)")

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
            EncoderSupport.log.info("[Pass \(params.passNumber)] Source audio: \(srcChannels)ch @ \(Int(srcSampleRate))Hz")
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
        try? FileManager.default.removeItem(at: params.outputURL)
        let writer = try AVAssetWriter(outputURL: params.outputURL, fileType: .mp4)

        // VBR quality mode: the encoder decides bits-per-frame to meet the
        // perceptual quality target. B-frames are enabled so it can redistribute
        // bits across the GOP freely.
        //
        // NOTE: AverageBitRate was previously used as a soft hint to cap overshoots,
        // but Apple's hardware HEVC encoder treats it as a hard ceiling that overrides
        // the Quality parameter. This made the q→size mapping non-monotonic (different
        // behavior with/without the hint) and caused the Regula Falsi loop to oscillate
        // instead of converging. Quality alone is the correct single lever.
        var compressionProps: [String: Any] = [
            kVTCompressionPropertyKey_Quality as String:          params.qualityQ,
            AVVideoMaxKeyFrameIntervalKey:                        params.keyInterval,
            AVVideoExpectedSourceFrameRateKey:                    params.fpsInt,
            AVVideoAllowFrameReorderingKey:                       true,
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
            EncoderSupport.log.info("[Pass \(params.passNumber)] Audio out: \(Int(safeBps/1000))kbps \(outChannels)ch @ \(Int(outSampleRate))Hz")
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
            EncoderSupport.log.error("[Pass \(params.passNumber)] reader.startReading failed: \(reader.error?.localizedDescription ?? "?")")
            throw reader.error ?? EncoderError.exportSessionFailed
        }
        guard writer.startWriting() else {
            EncoderSupport.log.error("[Pass \(params.passNumber)] writer.startWriting failed: \(writer.error?.localizedDescription ?? "?")")
            throw writer.error ?? EncoderError.exportSessionFailed
        }
        writer.startSession(atSourceTime: .zero)
        EncoderSupport.log.info("[Pass \(params.passNumber)] Pumping…")

        // ── Pump ─────────────────────────────────────────────────────────────
        var frames    = 0
        var videoDone = false
        var audioDone = (readerAudio == nil)

        while !videoDone || !audioDone {
            if params.cancelFlag.cancelled {
                EncoderSupport.log.info("[Pass \(params.passNumber)] Cancelled at frame \(frames)")
                if !videoDone { writerVideo.markAsFinished() }
                if !audioDone { writerAudio?.markAsFinished() }
                writer.cancelWriting(); reader.cancelReading()
                return
            }

            if !videoDone && writerVideo.isReadyForMoreMediaData {
                if let sample = readerVideo.copyNextSampleBuffer() {
                    if !writerVideo.append(sample) {
                        EncoderSupport.log.error("[Pass \(params.passNumber)] Video append failed @ \(frames): \(writer.error?.localizedDescription ?? "?")")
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
                            currentFPS: fps,
                            currentQ: params.qualityQ,
                            audioBitrate: Int(params.audioBps / 1000),
                            encodeWidth: finalW, encodeHeight: finalH
                        ))
                    }
                    if frames % 100 == 0 {
                        let e      = Date().timeIntervalSince(params.startDate)
                        let fpsStr = String(format: "%.1f", e > 0 ? Double(frames) / e : 0)
                        EncoderSupport.log.debug("[Pass \(params.passNumber)] Frame \(frames)/\(params.totalFrames) @ \(fpsStr) fps")

                        // ── Early-abort projection ────────────────────────────
                        // If the output file is already over the hard cap AND more
                        // than 33% of frames remain, the final size will only grow.
                        // Abort now to save time — the encode loop will handle retrying
                        // at a lower q or resolution.
                        let framesRemaining = params.totalFrames - frames
                        let pctRemaining    = Double(framesRemaining) / Double(params.totalFrames)
                        if pctRemaining > 0.33 {
                            if let attrs = try? FileManager.default.attributesOfItem(atPath: params.outputURL.path),
                               let currentBytes = attrs[.size] as? Int64,
                               Double(currentBytes) > params.hardCap {
                                EncoderSupport.log.info("[Pass \(params.passNumber)] Early abort: \(String(format:"%.2f",Double(currentBytes)/1_000_000))MB already exceeds cap \(String(format:"%.2f",params.hardCap/1_000_000))MB with \(String(format:"%.0f",pctRemaining*100))%% frames remaining")
                                params.abortInfo.setAborted(frames: frames, rawBytes: currentBytes)
                                if !videoDone { writerVideo.markAsFinished() }
                                if !audioDone { writerAudio?.markAsFinished() }
                                writer.cancelWriting(); reader.cancelReading()
                                return
                            }
                        }
                    }
                } else {
                    EncoderSupport.log.info("[Pass \(params.passNumber)] Video drained at frame \(frames)")
                    writerVideo.markAsFinished(); videoDone = true
                }
            }

            if !audioDone, let ra = readerAudio, let wa = writerAudio {
                if wa.isReadyForMoreMediaData {
                    if let sample = ra.copyNextSampleBuffer() {
                        if !wa.append(sample) {
                            EncoderSupport.log.error("[Pass \(params.passNumber)] Audio append failed: \(writer.error?.localizedDescription ?? "?")")
                        }
                    } else {
                        EncoderSupport.log.info("[Pass \(params.passNumber)] Audio drained")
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
            EncoderSupport.log.error("[Pass \(params.passNumber)] Reader error: \(err.localizedDescription)")
        }

        EncoderSupport.log.info("[Pass \(params.passNumber)] Finishing writer…")
        await writer.finishWriting()
        if let err = writer.error {
            EncoderSupport.log.error("[Pass \(params.passNumber)] finishWriting error: \(err.localizedDescription)")
            throw err
        }
        if let err = reader.error {
            EncoderSupport.log.error("[Pass \(params.passNumber)] Reader error post-finish: \(err.localizedDescription)")
            throw err
        }
        EncoderSupport.log.info("[Pass \(params.passNumber)] ✓ Complete")
    }
}

// MARK: - Errors

enum EncoderError: LocalizedError {
    case noVideoTrack, zeroDuration, exportSessionFailed, outputMissing
    case targetTooSmallForAudio(targetMB: Double, minimumMB: Double, durationSeconds: Double)
    case targetTooSmallForContainer(targetMB: Double, overheadMB: Double)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "The file contains no video track."
        case .zeroDuration:
            return "Video duration is zero or unreadable."
        case .exportSessionFailed:
            return "Could not create the encoding pipeline."
        case .outputMissing:
            return "Output file could not be written — check available disk space and permissions."
        case .targetTooSmallForAudio(let targetMB, let minimumMB, let durationSeconds):
            let mins = Int(durationSeconds) / 60
            let secs = Int(durationSeconds) % 60
            let dur  = mins > 0 ? "\(mins)m \(secs)s" : "\(secs)s"
            return "Target size \(String(format:"%.1f",targetMB)) MB is too small for this video. " +
                   "Audio alone at minimum quality requires \(String(format:"%.1f",minimumMB)) MB " +
                   "for a \(dur) clip. Try a target of at least \(String(format:"%.0f",ceil(minimumMB * 1.5))) MB."
        case .targetTooSmallForContainer(let targetMB, let overheadMB):
            return "Target size \(String(format:"%.1f",targetMB)) MB is smaller than the MP4 container " +
                   "overhead alone (\(String(format:"%.2f",overheadMB)) MB). " +
                   "The minimum viable target for this file is \(String(format:"%.1f",overheadMB * 2)) MB."
        }
    }
}
