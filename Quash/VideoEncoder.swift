import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import Combine
import os.log

// MARK: - Encoding Configuration

nonisolated struct EncodingConfig: Sendable {
    var targetFileSizeMB:      Double
    var inputURL:              URL
    var outputURL:             URL
    var allowResolutionReduce: Bool = false
    var encoder:               EncoderPreference = .automatic
}

/// Which HEVC encoder VideoToolbox may use.
nonisolated enum EncoderPreference: Sendable, CustomStringConvertible {
    /// Hardware when available, otherwise Apple's software encoder. What the app uses.
    case automatic
    /// Hardware only — the encode fails if no hardware encoder is available.
    case requireHardware
    /// Software only, even when hardware is available.
    case software

    /// Whether encodes with this preference run on the hardware encoder.
    var usesHardware: Bool {
        switch self {
        case .automatic:       EncoderSupport.hardwareHEVCAvailable
        case .requireHardware: true
        case .software:        false
        }
    }

    /// VideoToolbox encoder specification for AVAssetWriter's `AVVideoEncoderSpecificationKey`.
    var encoderSpecification: [String: Any]? {
        switch self {
        case .automatic:
            nil
        case .requireHardware:
            [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
        case .software:
            [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false]
        }
    }

    var description: String {
        switch self {
        case .automatic:       "automatic"
        case .requireHardware: "hardware"
        case .software:        "software"
        }
    }
}

// MARK: - Encoding Progress

nonisolated struct EncodingProgress: Sendable {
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

    var percentComplete: Double {
        guard totalFrames > 0 else { return 0 }
        return min(1, Double(framesEncoded) / Double(totalFrames))
    }
    var formattedElapsed:   String { Self.formatClock(elapsedSeconds) }
    var formattedRemaining: String { estimatedSecondsRemaining.map(Self.formatClock) ?? "—" }

    /// "m:ss" or "h:mm:ss".
    static func formatClock(_ seconds: Double) -> String {
        let t = Int(max(0, seconds)); let h = t/3600, m = (t%3600)/60, sec = t%60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                     : String(format: "%d:%02d", m, sec)
    }
}

// MARK: - Encoding Result

nonisolated enum EncodingResult: Sendable {
    case success(outputURL: URL, finalSizeMB: Double, duration: Double, resolutionScale: Double)
    case failure(String)
    case cancelled
    case cancelledWithResult(outputURL: URL, sizeMB: Double)
}

// MARK: - Pipeline types

nonisolated struct PipelineParams: Sendable {
    let inputURL:        URL
    let outputURL:       URL      // local temp path for this pass's output
    let qualityQ:        Double   // VBR quality 0.0–1.0
    let audioBps:        Double   // AAC bitrate for this pass (always > 0 if source has audio)
    let width:           Int      // even encode dimensions
    let height:          Int
    let resolutionScale: Double   // 1.0 = full, 0.5 = half linear dims
    let fpsInt:          Int
    let totalFrames:     Int
    let encoder:         EncoderPreference
    let hwAvail:         Bool     // for progress reporting
    let cancelFlag:      CancelFlag
    let startDate:       Date
    let passNumber:      Int
    let totalPasses:     Int
    let hardCap:         Double   // effective byte budget — abort early if projection exceeds this
}

nonisolated enum PipelineOutcome: Sendable {
    case completed
    case cancelled
    /// Pass was stopped early because it was clearly going to overshoot.
    case abortedEarly(frames: Int, bytes: Int64)
}

nonisolated struct AssetInfo: Sendable {
    let duration:    Double
    let naturalSize: CGSize   // display orientation
    let frameRate:   Double
    let bitrate:     Double
    let hasAudio:    Bool
}

// MARK: - Encoder

@MainActor
final class VideoEncoder: ObservableObject {

    @Published var progress  = EncodingProgress()
    @Published var state: EncoderState = .idle

    enum EncoderState { case idle, probing, encoding, done(EncodingResult) }

    private let cancelFlag = CancelFlag()

    // Opinionated constants — nonisolated so encodeBody can access without actor hop
    nonisolated static let keyInterval  = 60
    nonisolated static let aacFloorBps  = 64_000.0
    nonisolated static let aacMaxBps    = 160_000.0

    // MARK: - Probe

    private nonisolated static func probeAsset(_ url: URL) async throws -> AssetInfo {
        EncoderSupport.log.info("Probing: \(url.lastPathComponent)")
        let asset    = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw EncoderError.noVideoTrack
        }
        let hasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        let (size, transform, fps, bps) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate)
        // 90°/270° rotation swaps width and height.
        let displaySize: CGSize = abs(transform.a) < 0.001 && abs(transform.d) < 0.001
            ? CGSize(width: size.height, height: size.width) : size
        EncoderSupport.log.info("Probe — \(String(format:"%.2f",duration))s \(Int(displaySize.width))×\(Int(displaySize.height)) \(String(format:"%.2f",Double(fps)))fps \(Int(bps/1000))kbps audio=\(hasAudio)")
        return AssetInfo(duration: duration, naturalSize: displaySize,
                         frameRate: Double(fps), bitrate: Double(bps), hasAudio: hasAudio)
    }

    /// Scaled encode dimensions, rounded down to even numbers (HEVC 4:2:0 requirement).
    nonisolated static func encodeDimensions(_ size: CGSize, scale: Double) -> (width: Int, height: Int) {
        (max(2, Int(size.width * scale)) & ~1, max(2, Int(size.height * scale)) & ~1)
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
        EncoderSupport.log.info("Container overhead: \(String(format:"%.1f",overhead/1024)) KB (video \(String(format:"%.1f",videoTrack/1024)) KB, audio \(String(format:"%.1f",audioTrack/1024)) KB, +10%)")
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

    /// hwSlots: how many parallel encode passes to run per round (= hardware encoder slot count).
    /// 1 on software-only / single-engine machines; Regula Falsi single-probe is used in that case.
    func encode(config: EncodingConfig, hwSlots: Int = 1) {
        cancelFlag.cancelled = false
        state = .probing
        let flag  = cancelFlag
        let slots = max(1, hwSlots)
        Task.detached(priority: .utility) { [weak self] in
            await self?.encodeBody(config: config, cancelFlag: flag, hwSlots: slots)
        }
    }

    // All encoding work runs here — nonisolated so it never holds the main thread.
    // @Published writes use Task { @MainActor [weak self] in ... } fire-and-forget.
    private nonisolated func encodeBody(config: EncodingConfig, cancelFlag: CancelFlag,
                                        hwSlots: Int) async {
        EncoderSupport.log.info("━━━ Quash encode — target: \(String(format:"%.1f",config.targetFileSizeMB)) MB resReduce: \(config.allowResolutionReduce) slots: \(hwSlots)")

        @Sendable func publishState(_ s: VideoEncoder.EncoderState) {
            Task { @MainActor [weak self] in self?.state = s }
        }
        @Sendable func publishProgress(_ p: EncodingProgress) {
            Task { @MainActor [weak self] in self?.progress = p }
        }

        let fm          = FileManager.default
        let hwAvailable = config.encoder.usesHardware
        let encodeID    = UUID()
        func workURL(slot: Int) -> URL {
            fm.temporaryDirectory.appendingPathComponent("quash_work_\(encodeID.uuidString)_\(slot).mp4")
        }

        do {
            let asset = try await VideoEncoder.probeAsset(config.inputURL)
            let duration = asset.duration, naturalSize = asset.naturalSize, hasAudio = asset.hasAudio
            guard duration > 0 else { throw EncoderError.zeroDuration }

            let safeFPS     = asset.frameRate > 0 ? asset.frameRate : 30.0
            let fpsInt      = Int(safeFPS)
            let totalFrames = max(1, Int(duration * safeFPS))

            let targetBytes    = config.targetFileSizeMB * 1_000_000
            let overhead       = VideoEncoder.containerOverheadBytes(
                durationSeconds: duration, hasAudio: hasAudio, fps: safeFPS)
            let effectiveBytes = targetBytes - overhead
            EncoderSupport.log.info("Budget — target: \(String(format:"%.2f",config.targetFileSizeMB)) MB, streams: \(String(format:"%.2f",effectiveBytes/1_000_000)) MB, overhead: \(String(format:"%.1f",overhead/1024)) KB")

            if effectiveBytes <= 0 {
                throw EncoderError.targetTooSmallForContainer(
                    targetMB: config.targetFileSizeMB, overheadMB: overhead / 1_000_000)
            }
            if hasAudio {
                let minAudioBytes = VideoEncoder.aacFloorBps * duration / 8.0
                if minAudioBytes >= effectiveBytes {
                    throw EncoderError.targetTooSmallForAudio(
                        targetMB:        config.targetFileSizeMB,
                        minimumMB:       (minAudioBytes + overhead) / 1_000_000,
                        durationSeconds: duration)
                }
            }

            let fixedAudioBps = VideoEncoder.audioBps(
                effectiveBytes: effectiveBytes, durationSeconds: duration, hasAudio: hasAudio)

            let videoBudgetBytes = max(0, effectiveBytes - fixedAudioBps / 8.0 * duration)
            let targetVideoBps   = videoBudgetBytes * 8.0 / duration
            let compressionRatio = asset.bitrate > 0 ? targetVideoBps / asset.bitrate : 0.5
            let initialQ         = min(0.85, max(0.30, 0.30 + pow(compressionRatio, 0.6) * 0.55))

            EncoderSupport.log.info("Audio: \(Int(fixedAudioBps/1000)) kbps | Initial q: \(String(format:"%.3f",initialQ))")

            publishState(.encoding)
            let startDate = Date()

            // ── Round loop — parallel N-sample Regula Falsi ───────────────────
            //
            // Each round dispatches hwSlots encode passes in parallel, probing q
            // values spread evenly across the current bracket [loQ, hiQ].
            // After each round the bracket is tightened from all results:
            //   new loQ = highest-q undershoot  (tightest lo side)
            //   new hiQ = lowest-q  overshoot   (tightest hi side)
            //
            // With hwSlots == 1, classic Regula Falsi interpolation picks the
            // single probe point.
            //
            // Illinois modification: when all results in a round land on one side
            // (stagnation), halve the opposite side's size estimate.
            //
            // Phase progression: resScale 1.0 → 0.5 → 0.25 → 0.125.
            // Each phase resets the bracket; maxRoundsPerPhase rounds per phase.

            let maxRoundsPerPhase = 6
            let maxPhases         = 4
            let maxTotalPasses    = 16
            let totalPassesShown  = maxRoundsPerPhase * maxPhases * hwSlots
            let hardCap           = effectiveBytes
            let softFloor         = effectiveBytes * 0.90   // accept if within 10% of target

            var currentQ          = initialQ
            var currentResScale   = 1.0
            var totalPassCount    = 0
            var roundInPhase      = 0
            var phaseNumber       = 1

            // Result closest to hardCap in the most recent round (0 = no rounds yet).
            var closestBytes:          Double = 0
            var prevRoundClosestBytes: Double = 0

            let sourceSizeEstimate = max(hardCap * 3.0, asset.bitrate * duration / 8.0)

            var bracketLoQ = 0.10;  var bracketLoSize = 1.0
            var bracketHiQ = 1.0;   var bracketHiSize = sourceSizeEstimate
            var loStuckCount = 0;   var hiStuckCount  = 0

            // bracketHiVirtual stays true until a real overshoot measurement replaces the
            // pre-seeded virtual hi=(1.0, sourceSizeEstimate). It gates Illinois on the hi
            // side, log-space interpolation, resolution drops, and the source-smaller exit.
            var bracketHiVirtual       = true
            var lastRoundAllUndershoot = false

            var bestUndershootURL:   URL?   = nil
            var bestUndershootBytes: Double = 0
            var bestUndershootScale: Double = 1.0

            struct PassResult: Sendable {
                let q:       Double
                let bytes:   Double
                let workURL: URL
            }

            outerLoop: while !cancelFlag.cancelled {

                // ── Pre-round gate ─────────────────────────────────────────────
                let lastWasOvershoot = closestBytes > hardCap

                var droppedResolution = false
                while config.allowResolutionReduce && phaseNumber < maxPhases {
                    let phaseExhausted = roundInPhase >= maxRoundsPerPhase && lastWasOvershoot
                    let resFloor = max(0.10, 0.30 * currentResScale)
                    let atFloor  = currentQ <= resFloor && lastWasOvershoot
                    // Only drop resolution at the quality floor, or when the phase is exhausted
                    // and no real overshoot has been measured. A real hi measurement proves the
                    // target IS reachable here — dropping would discard a valid bracket.
                    guard atFloor || (phaseExhausted && bracketHiVirtual) else { break }

                    let qBefore = currentQ
                    currentResScale *= 0.5
                    phaseNumber     += 1
                    roundInPhase     = 0
                    bracketLoQ = 0.10; bracketLoSize = 1.0
                    let scaledEst = sourceSizeEstimate * currentResScale * currentResScale
                    bracketHiQ = 1.0; bracketHiSize = max(hardCap * 3.0, scaledEst)
                    loStuckCount = 0; hiStuckCount = 0
                    prevRoundClosestBytes = 0
                    bracketHiVirtual = true       // new phase → hi bracket is virtual again
                    lastRoundAllUndershoot = false

                    let refBytes      = closestBytes > 0 ? closestBytes : effectiveBytes * 3
                    let impliedTarget = effectiveBytes / 0.25
                    currentQ          = min(0.95, max(0.31, qBefore * pow(impliedTarget / refBytes, 0.5)))

                    let (newW, newH) = VideoEncoder.encodeDimensions(naturalSize, scale: currentResScale)
                    EncoderSupport.log.info("Pre-round gate: \(atFloor ? "q at floor" : "phase exhausted") → \(newW)×\(newH) scale=\(String(format:"%.3f",currentResScale)) q \(String(format:"%.3f",qBefore)) → \(String(format:"%.3f",currentQ))")
                    droppedResolution = true
                }

                if !droppedResolution {
                    let bracketWidth = bracketHiQ - bracketLoQ
                    let stalledAtTop = currentQ >= 0.95 && totalPassCount > hwSlots
                                    && abs(closestBytes - prevRoundClosestBytes) < 50_000

                    // Phase exhaustion only exits while hi is virtual — with a real hi
                    // measurement RF keeps converging until bracket/pass-cap stop it.
                    if bracketHiVirtual && roundInPhase >= maxRoundsPerPhase && lastWasOvershoot { break outerLoop }
                    if stalledAtTop {
                        EncoderSupport.log.info("Pre-round gate: q at ceiling and stalled — source is smaller than target, accepting \(String(format:"%.2f",closestBytes/1_000_000)) MB")
                        break outerLoop
                    }
                    // Source is smaller than target: hi never measured, last round all
                    // undershoots, and lo already near q=1.0 — no q can fill the target.
                    if bracketHiVirtual && lastRoundAllUndershoot && bracketLoQ >= 0.90 {
                        EncoderSupport.log.info("Pre-round gate: source is smaller than target (best \(String(format:"%.2f",bestUndershootBytes/1_000_000)) MB at q=\(String(format:"%.3f",bracketLoQ))) — accepting")
                        break outerLoop
                    }
                    if bracketWidth < 0.008 && totalPassCount > 0 {
                        EncoderSupport.log.info("Pre-round gate: bracket converged (width \(String(format:"%.4f",bracketWidth))) — accepting best undershoot \(String(format:"%.2f",bestUndershootBytes/1_000_000)) MB")
                        break outerLoop
                    }
                    if totalPassCount >= maxTotalPasses {
                        EncoderSupport.log.info("Pre-round gate: hard pass cap (\(totalPassCount)) — accepting best result")
                        break outerLoop
                    }
                }

                roundInPhase += 1

                // ── Generate candidate q values ───────────────────────────────
                let loQ = bracketLoQ, hiQ = bracketHiQ
                let candidates: [Double]
                if totalPassCount == 0 {
                    // First probe of the entire encode: use initialQ (from the compression
                    // ratio), not RF. RF against the virtual hi seed drags this far too low.
                    candidates = [min(0.95, max(0.10, initialQ))]
                } else if hwSlots == 1 {
                    if bracketHiVirtual && loStuckCount >= 2 {
                        // RF keeps interpolating low against the unrealistically large virtual
                        // hi estimate. Bisect toward q=1.0 to force a real hi measurement.
                        let bisect = (loQ + 1.0) / 2.0
                        let margin = max(0.001, (1.0 - loQ) * 0.05)
                        candidates = [min(0.95, max(loQ + margin, bisect))]
                        EncoderSupport.log.info("  bracket hi virtual + stalled — bisecting to q=\(String(format:"%.3f",candidates[0]))")
                    } else if bracketHiSize > bracketLoSize {
                        // HEVC q→size is roughly exponential, so with two real endpoints
                        // interpolate in log-size space (linear undershoots a convex curve).
                        // The 1-byte lo seed would collapse log-space t to 1, so skip it then.
                        let t: Double
                        if !bracketHiVirtual && bracketLoSize > hardCap * 0.01 {
                            t = (log(hardCap) - log(bracketLoSize)) / (log(bracketHiSize) - log(bracketLoSize))
                        } else {
                            t = (hardCap - bracketLoSize) / (bracketHiSize - bracketLoSize)
                        }
                        let interp = loQ + t * (hiQ - loQ)
                        let margin = max(0.001, (hiQ - loQ) * 0.05)
                        candidates = [min(hiQ - margin, max(loQ + margin, interp))]
                    } else {
                        let ratio = effectiveBytes / max(1.0, closestBytes > 0 ? closestBytes : effectiveBytes * 2.0)
                        candidates = [min(0.95, max(0.10, currentQ * ratio))]
                    }
                } else {
                    // N > 1: divide the bracket into N+1 segments and probe each division,
                    // so one round collapses the bracket to ≤ 1/(N+1) of its width.
                    let step = (hiQ - loQ) / Double(hwSlots + 1)
                    candidates = (1...hwSlots).map { loQ + step * Double($0) }
                }

                let (encW, encH) = VideoEncoder.encodeDimensions(naturalSize, scale: currentResScale)

                EncoderSupport.log.info("━━ Round \(roundInPhase) [phase \(phaseNumber)/\(maxPhases) slots=\(hwSlots)] q=[\(candidates.map { String(format:"%.3f",$0) }.joined(separator:","))] bracket=[\(String(format:"%.3f",loQ)),\(String(format:"%.3f",hiQ))]")

                publishProgress(EncodingProgress(
                    totalFrames: totalFrames,
                    elapsedSeconds: Date().timeIntervalSince(startDate),
                    isHardwareAccelerated: hwAvailable,
                    passNumber: totalPassCount + 1,
                    totalPasses: totalPassesShown,
                    resolutionScale: currentResScale,
                    currentQ: candidates[0],
                    audioBitrate: Int(fixedAudioBps / 1000),
                    encodeWidth: encW, encodeHeight: encH
                ))

                // ── Run N passes in parallel ───────────────────────────────────
                let roundStart = Date()
                let roundResults = try await withThrowingTaskGroup(of: PassResult.self) { group in
                    for (slotIdx, q) in candidates.enumerated() {
                        let params = PipelineParams(
                            inputURL:        config.inputURL,
                            outputURL:       workURL(slot: slotIdx),
                            qualityQ:        q,
                            audioBps:        fixedAudioBps,
                            width:           encW,
                            height:          encH,
                            resolutionScale: currentResScale,
                            fpsInt:          fpsInt,
                            totalFrames:     totalFrames,
                            encoder:         config.encoder,
                            hwAvail:         hwAvailable,
                            cancelFlag:      cancelFlag,
                            startDate:       roundStart,
                            passNumber:      totalPassCount + slotIdx + 1,
                            totalPasses:     totalPassesShown,
                            hardCap:         hardCap
                        )
                        // Only slot 0 drives the UI progress bar to avoid concurrent writes
                        let drivesUI = slotIdx == 0

                        group.addTask(priority: .utility) {
                            let outcome = try await VideoEncoder.runPipeline(params: params) { p in
                                guard drivesUI else { return }
                                var p = p
                                p.elapsedSeconds = Date().timeIntervalSince(startDate)  // whole-encode elapsed
                                publishProgress(p)
                            }
                            let bytes: Double
                            switch outcome {
                            case .abortedEarly(let frames, let rawBytes):
                                // Project the full size so the bracket still gets a measurement.
                                bytes = Double(rawBytes) * Double(totalFrames) / Double(max(1, frames))
                                EncoderSupport.log.info("[Pass \(params.passNumber)] aborted at \(frames)/\(totalFrames), projected=\(String(format:"%.2f",bytes/1_000_000)) MB")
                            case .completed, .cancelled:
                                bytes = EncoderSupport.fileSize(params.outputURL).map(Double.init) ?? 0
                            }
                            return PassResult(q: q, bytes: bytes, workURL: params.outputURL)
                        }
                    }
                    var results: [PassResult] = []
                    for try await result in group { results.append(result) }
                    return results.sorted { $0.q < $1.q }
                }

                totalPassCount += candidates.count
                if cancelFlag.cancelled { break outerLoop }

                // ── Process round results ──────────────────────────────────────
                var roundNewLo: PassResult? = nil   // highest-q undershoot
                var roundNewHi: PassResult? = nil   // lowest-q overshoot

                for result in roundResults {
                    let isOvershoot = result.bytes > hardCap
                    let pct = ((result.bytes / targetBytes) - 1.0) * 100
                    EncoderSupport.log.info("  q=\(String(format:"%.3f",result.q)) → \(String(format:"%.2f",result.bytes/1_000_000)) MB (\(String(format:"%+.1f",pct))%) \(isOvershoot ? "OVER" : "under")")

                    if isOvershoot {
                        if roundNewHi == nil { roundNewHi = result }   // results are sorted by q
                    } else {
                        roundNewLo = result
                        if result.bytes > bestUndershootBytes {
                            let tmpURL = AppDelegate.tmpBestURL(id: encodeID)
                            do {
                                try EncoderSupport.copyFile(from: result.workURL, to: tmpURL)
                                bestUndershootURL   = tmpURL
                                bestUndershootBytes = result.bytes
                                bestUndershootScale = currentResScale
                                EncoderSupport.log.info("  → saved best undershoot: \(String(format:"%.2f",result.bytes/1_000_000)) MB")
                            } catch {
                                EncoderSupport.log.error("  → failed to save best undershoot: \(error.localizedDescription)")
                            }
                        }
                    }
                    try? fm.removeItem(at: result.workURL)
                }

                // Tighten bracket from round results
                if let lo = roundNewLo { bracketLoQ = lo.q; bracketLoSize = lo.bytes }
                if let hi = roundNewHi {
                    bracketHiQ = hi.q; bracketHiSize = hi.bytes
                    bracketHiVirtual = false   // a real overshoot measurement replaced the seed
                }

                // Illinois modification: stagnation on one side → halve the other's estimate.
                // Hi side is only halved when it's a real measurement; halving the virtual seed
                // causes wild overshoots (bisection in candidate generation handles that case).
                let allOvershoot  = roundNewLo == nil
                let allUndershoot = roundNewHi == nil
                if allOvershoot {
                    hiStuckCount += 1; loStuckCount = 0
                    if hiStuckCount >= 2 && bracketLoSize * 0.5 < bracketHiSize {
                        bracketLoSize *= 0.5
                    }
                } else if allUndershoot {
                    loStuckCount += 1; hiStuckCount = 0
                    if loStuckCount >= 2 && !bracketHiVirtual && bracketHiSize * 0.5 > bracketLoSize {
                        bracketHiSize *= 0.5
                    }
                } else {
                    loStuckCount = 0; hiStuckCount = 0
                }
                lastRoundAllUndershoot = allUndershoot

                // Update tracking for next pre-round gate
                prevRoundClosestBytes = closestBytes
                if let closest = roundResults.min(by: { abs($0.bytes - hardCap) < abs($1.bytes - hardCap) }) {
                    closestBytes = closest.bytes
                    currentQ     = closest.q
                }

                // ── Success check ──────────────────────────────────────────────
                if let hit = roundResults.first(where: { $0.bytes >= softFloor && $0.bytes <= hardCap }) {
                    EncoderSupport.log.info("✓ Within budget — q=\(String(format:"%.3f",hit.q)) \(String(format:"%.2f",hit.bytes/1_000_000)) MB")
                    break outerLoop
                }
            }

            // ── Post-loop: handle cancel ───────────────────────────────────────
            if cancelFlag.cancelled {
                for slot in 0..<hwSlots { try? fm.removeItem(at: workURL(slot: slot)) }
                var result = EncodingResult.cancelled
                if let tmp = bestUndershootURL {
                    let savedMB = bestUndershootBytes / 1_000_000
                    do {
                        try EncoderSupport.copyFile(from: tmp, to: config.outputURL)
                        EncoderSupport.log.info("Cancel: saved best undershoot \(String(format:"%.2f",savedMB)) MB → \(config.outputURL.lastPathComponent)")
                        result = .cancelledWithResult(outputURL: config.outputURL, sizeMB: savedMB)
                    } catch {
                        EncoderSupport.log.error("Cancel: failed to save undershoot — \(error.localizedDescription)")
                    }
                    try? fm.removeItem(at: tmp)
                }
                publishState(.done(result))
                return
            }

            // ── Copy best result to final destination ──────────────────────────
            guard let srcURL = bestUndershootURL, fm.fileExists(atPath: srcURL.path) else {
                throw EncoderError.outputMissing
            }

            // Directory-level sandbox access is granted before encoding starts
            // (BatchQueue starts accessing the item's outputDirectoryURL).
            EncoderSupport.log.info("Copying result to destination…")
            try EncoderSupport.copyFile(from: srcURL, to: config.outputURL) { pct in
                publishProgress(EncodingProgress(
                    elapsedSeconds: Date().timeIntervalSince(startDate),
                    isHardwareAccelerated: hwAvailable,
                    isCopying: true, copyProgress: pct
                ))
            }
            try? fm.removeItem(at: srcURL)

            let finalOnDisk = Double(EncoderSupport.fileSize(config.outputURL) ?? 0) / 1_000_000
            let wallTime    = Date().timeIntervalSince(startDate)
            EncoderSupport.log.info("━━━ Done — on-disk: \(String(format:"%.2f",finalOnDisk)) MB in \(String(format:"%.1f",wallTime))s (target: \(String(format:"%.2f",config.targetFileSizeMB)) MB)")
            if finalOnDisk > config.targetFileSizeMB {
                EncoderSupport.log.warning("⚠️ \(String(format:"%.2f",finalOnDisk)) MB exceeds target \(String(format:"%.2f",config.targetFileSizeMB)) MB")
            }
            publishState(.done(.success(outputURL: config.outputURL,
                                        finalSizeMB: finalOnDisk, duration: wallTime,
                                        resolutionScale: bestUndershootScale)))
        } catch {
            EncoderSupport.log.error("Encode failed: \(error.localizedDescription)")
            publishState(.done(.failure(error.localizedDescription)))
        }
    }

    // MARK: - Cancel

    /// Requests cancellation. The encode stops at its next pump iteration, saves the best
    /// under-target attempt if there is one, then publishes `.done(.cancelled)` or
    /// `.done(.cancelledWithResult)`. State is deliberately not changed here — observers
    /// must keep resources (e.g. output-directory access) alive until that final state.
    func cancel() {
        EncoderSupport.log.info("Cancel requested")
        cancelFlag.cancelled = true
    }

    // MARK: - Pipeline

    private nonisolated static func runPipeline(
        params: PipelineParams,
        onProgress: @Sendable @escaping (EncodingProgress) -> Void
    ) async throws -> PipelineOutcome {

        let tag = "[Pass \(params.passNumber)]"
        EncoderSupport.log.info("\(tag) \(params.width)×\(params.height) q=\(String(format:"%.3f",params.qualityQ)) audio=\(Int(params.audioBps/1000))kbps encoder=\(params.encoder)")

        let asset = AVURLAsset(url: params.inputURL)

        // ── Reader ───────────────────────────────────────────────────────────
        let reader = try AVAssetReader(asset: asset)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw EncoderError.noVideoTrack
        }

        let readerVideo = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String:
                                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        readerVideo.alwaysCopiesSampleData = false
        reader.add(readerVideo)

        // Audio: always encode if present — never dropped
        var audio: (reader: AVAssetReaderTrackOutput, writer: AVAssetWriterInput)? = nil
        var srcChannels   = 2
        var srcSampleRate = 44_100.0
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        if let audioTrack {
            if let fmt = try await audioTrack.load(.formatDescriptions).first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
                srcChannels   = Int(asbd.mChannelsPerFrame)
                srcSampleRate = asbd.mSampleRate
            }
            EncoderSupport.log.info("\(tag) Source audio: \(srcChannels)ch @ \(Int(srcSampleRate))Hz")
        }

        // ── Writer ───────────────────────────────────────────────────────────
        try? FileManager.default.removeItem(at: params.outputURL)
        let writer = try AVAssetWriter(outputURL: params.outputURL, fileType: .mp4)

        // VBR quality mode is the single lever. Do NOT add AverageBitRate: Apple's HW
        // HEVC encoder treats it as a hard ceiling that overrides Quality, breaking the
        // monotonic q→size mapping the Regula Falsi loop depends on.
        let compressionProps: [String: Any] = [
            kVTCompressionPropertyKey_Quality as String: params.qualityQ,
            AVVideoMaxKeyFrameIntervalKey:               VideoEncoder.keyInterval,
            AVVideoExpectedSourceFrameRateKey:           params.fpsInt,
            AVVideoAllowFrameReorderingKey:              true,
        ]
        var videoSettings: [String: Any] = [
            AVVideoCodecKey:                 AVVideoCodecType.hevc,
            AVVideoWidthKey:                 params.width,
            AVVideoHeightKey:                params.height,
            AVVideoCompressionPropertiesKey: compressionProps,
        ]
        // Encoder choice goes in the encoder *specification*. (The compression property
        // UsingHardwareAcceleratedVideoEncoder is read-only and can't select an encoder.)
        if let spec = params.encoder.encoderSpecification {
            videoSettings[AVVideoEncoderSpecificationKey] = spec
        }

        let writerVideo = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        writerVideo.expectsMediaDataInRealTime = false
        writerVideo.transform = try await videoTrack.load(.preferredTransform)
        writer.add(writerVideo)

        if let audioTrack {
            let ar = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey:             kAudioFormatLinearPCM,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey:     false,
                AVLinearPCMBitDepthKey:    16,
            ])
            ar.alwaysCopiesSampleData = false
            reader.add(ar)

            let outChannels   = min(srcChannels, 2)
            let outSampleRate = srcSampleRate >= 44_100 ? 44_100.0 : 22_050.0
            let safeBps       = max(params.audioBps, outChannels == 1 ? 32_000 : VideoEncoder.aacFloorBps)
            EncoderSupport.log.info("\(tag) Audio out: \(Int(safeBps/1000))kbps \(outChannels)ch @ \(Int(outSampleRate))Hz")
            let aw = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey:         kAudioFormatMPEG4AAC,
                AVEncoderBitRateKey:   Int(safeBps),
                AVSampleRateKey:       outSampleRate,
                AVNumberOfChannelsKey: outChannels,
            ])
            aw.expectsMediaDataInRealTime = false
            writer.add(aw)
            audio = (ar, aw)
        }

        // ── Start ────────────────────────────────────────────────────────────
        guard reader.startReading() else {
            EncoderSupport.log.error("\(tag) reader.startReading failed: \(reader.error?.localizedDescription ?? "?")")
            throw reader.error ?? EncoderError.exportSessionFailed
        }
        guard writer.startWriting() else {
            EncoderSupport.log.error("\(tag) writer.startWriting failed: \(writer.error?.localizedDescription ?? "?")")
            throw writer.error ?? EncoderError.exportSessionFailed
        }
        writer.startSession(atSourceTime: .zero)
        EncoderSupport.log.info("\(tag) Pumping…")

        func abandon() {
            writer.cancelWriting()
            reader.cancelReading()
        }

        // ── Pump ─────────────────────────────────────────────────────────────
        var frames    = 0
        var videoDone = false
        var audioDone = (audio == nil)

        while !videoDone || !audioDone {
            if params.cancelFlag.cancelled {
                EncoderSupport.log.info("\(tag) Cancelled at frame \(frames)")
                abandon()
                return .cancelled
            }

            // Sleep at the bottom of the loop whenever neither track did any I/O.
            // Don't narrow this to "no track ready": that hot-spins with no audio track
            // or after audio drains, starving the shared HW encoder (60 → 10 fps with
            // parallel passes).
            var didWork = false

            if !videoDone && writerVideo.isReadyForMoreMediaData {
                didWork = true
                if let sample = readerVideo.copyNextSampleBuffer() {
                    if !writerVideo.append(sample) {
                        EncoderSupport.log.error("\(tag) Video append failed @ \(frames): \(writer.error?.localizedDescription ?? "?")")
                    }
                    frames += 1

                    if frames % 10 == 0 {
                        let pct     = min(1.0, Double(frames) / Double(params.totalFrames))
                        let elapsed = Date().timeIntervalSince(params.startDate)
                        onProgress(EncodingProgress(
                            framesEncoded: frames, totalFrames: params.totalFrames,
                            elapsedSeconds: elapsed,
                            estimatedSecondsRemaining: pct > 0.02 ? elapsed / pct * (1 - pct) : nil,
                            isHardwareAccelerated: params.hwAvail,
                            passNumber: params.passNumber, totalPasses: params.totalPasses,
                            resolutionScale: params.resolutionScale,
                            currentFPS: elapsed > 0 ? Double(frames) / elapsed : 0,
                            currentQ: params.qualityQ,
                            audioBitrate: Int(params.audioBps / 1000),
                            encodeWidth: params.width, encodeHeight: params.height
                        ))
                    }

                    // ── Early abort (every 100 frames, while ≥5% remains) ─────
                    //   A. On-disk bytes already exceed hardCap — can only grow.
                    //   B. Once ≥40% encoded, projected size > 2× hardCap.
                    // The 40% / 2× thresholds are deliberately conservative: tighter values
                    // false-abort on complex openings. Borderline overshoots run to completion
                    // so the bracket gets a real measurement.
                    let encodedFraction = Double(frames) / Double(params.totalFrames)
                    if frames % 100 == 0, encodedFraction < 0.95,
                       let currentBytes = EncoderSupport.fileSize(params.outputURL), currentBytes > 0 {
                        let alreadyOver   = Double(currentBytes) > params.hardCap
                        let projected     = Double(currentBytes) / encodedFraction
                        let projectedOver = encodedFraction >= 0.40 && projected > params.hardCap * 2.0

                        if alreadyOver || projectedOver {
                            EncoderSupport.log.info("\(tag) Early abort (\(alreadyOver ? "over" : "projected")): current=\(String(format:"%.2f",Double(currentBytes)/1_000_000))MB projected=\(String(format:"%.2f",projected/1_000_000))MB cap=\(String(format:"%.2f",params.hardCap/1_000_000))MB \(String(format:"%.0f",(1 - encodedFraction)*100))% remaining")
                            abandon()
                            return .abortedEarly(frames: frames, bytes: currentBytes)
                        }
                    }
                } else {
                    EncoderSupport.log.info("\(tag) Video drained at frame \(frames)")
                    writerVideo.markAsFinished(); videoDone = true
                }
            }

            if !audioDone, let audio, audio.writer.isReadyForMoreMediaData {
                didWork = true
                if let sample = audio.reader.copyNextSampleBuffer() {
                    if !audio.writer.append(sample) {
                        EncoderSupport.log.error("\(tag) Audio append failed: \(writer.error?.localizedDescription ?? "?")")
                    }
                } else {
                    EncoderSupport.log.info("\(tag) Audio drained")
                    audio.writer.markAsFinished(); audioDone = true
                }
            }

            if !didWork {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        EncoderSupport.log.info("\(tag) Finishing writer…")
        await writer.finishWriting()
        if let err = writer.error ?? reader.error {
            EncoderSupport.log.error("\(tag) finish error: \(err.localizedDescription)")
            throw err
        }
        EncoderSupport.log.info("\(tag) ✓ Complete")
        return .completed
    }
}

// MARK: - Errors

nonisolated enum EncoderError: LocalizedError {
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
