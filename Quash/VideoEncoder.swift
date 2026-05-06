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

    /// hwSlots: how many parallel encode passes to run per round (= hardware encoder slot count).
    /// Pass 1 for software-only machines; Regula Falsi single-probe is used in that case.
    func encode(config: EncodingConfig, hwSlots: Int = 1) {
        cancelFlag.cancelled = false
        state = .probing
        let flag  = cancelFlag
        let hw    = hardwareAvailable
        let encodeID = UUID()
        let slots = max(1, hwSlots)
        Task.detached(priority: .utility) { [weak self] in
            await self?._encodeBody(config: config, cancelFlag: flag, hwAvailable: hw,
                                    encodeID: encodeID, hwSlots: slots)
        }
    }

    // All encoding work runs here — nonisolated so it never holds the main thread.
    // @Published writes use Task { @MainActor [weak self] in ... } fire-and-forget.
    nonisolated func _encodeBody(config: EncodingConfig, cancelFlag: CancelFlag,
                                  hwAvailable: Bool, encodeID: UUID = UUID(),
                                  hwSlots: Int = 1) async {
        EncoderSupport.log.info("━━━ Quash encode — target: \(String(format:"%.1f",config.targetFileSizeMB)) MB resReduce: \(config.allowResolutionReduce) slots: \(hwSlots)")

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

            let audioBytes       = fixedAudioBps / 8.0 * duration
            let videoBudgetBytes = max(0, effectiveBytes - audioBytes)
            let targetVideoBps   = duration > 0 ? videoBudgetBytes * 8.0 / duration : 0
            let compressionRatio = sourceBps > 0 ? targetVideoBps / sourceBps : 0.5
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
            // With hwSlots == 1 (software-only), classic Regula Falsi interpolation
            // picks the single probe point, preserving the original behaviour.
            //
            // Illinois modification: when all results in a round land on one side
            // (stagnation), halve the opposite side's size estimate.
            //
            // Phase progression: resScale 1.0 → 0.5 → 0.25 → 0.125.
            // Each phase resets the bracket; maxRoundsPerPhase rounds per phase.

            var currentQ          = initialQ
            var currentResScale   = 1.0
            let maxRoundsPerPhase = 6
            let maxPhases         = 4
            let hardCap           = effectiveBytes
            let softFloor         = effectiveBytes * 0.90   // accept if within 10% of target
            var finalMB: Double   = 0
            var finalResScale     = 1.0
            var totalPassCount    = 0
            var roundInPhase      = 0
            var phaseNumber       = 1

            let sourceSizeEstimate = max(hardCap * 3.0, sourceBps * duration / 8.0)

            var bracketLoQ:    Double? = 0.10;  var bracketLoSize: Double = 1.0
            var bracketHiQ:    Double? = 1.0;   var bracketHiSize: Double = sourceSizeEstimate
            var loStuckCount   = 0;             var hiStuckCount   = 0

            var bestUndershootURL:   URL?   = nil
            var bestUndershootMB:    Double = 0
            var bestUndershootScale: Double = 1.0
            var prevRoundBestBytes: Double  = 0

            // Degenerate-case detection: source video is already smaller than the target.
            // bracketHiVirtual stays true until a real overshoot measurement replaces the
            // pre-seeded virtual hi=(1.0, sourceSizeEstimate).  If the hi bracket was never
            // replaced by a real measurement AND the last full round was all undershoots AND
            // the lo bracket has converged near q=1.0, the source can't fill the target.
            var bracketHiVirtual       = true
            var lastRoundAllUndershoot = false

            // Sendable result type for withThrowingTaskGroup
            struct PassResult: Sendable {
                let q:       Double
                let bytes:   Double
                let workURL: URL
                let slotIdx: Int
            }

            outerLoop: while !cancelFlag.cancelled {

                // ── Pre-round gate ─────────────────────────────────────────────
                let lastWasOvershoot = finalMB * 1_000_000 > hardCap

                var droppedResolution = false
                while config.allowResolutionReduce && phaseNumber < maxPhases {
                    let phaseExhausted = roundInPhase >= maxRoundsPerPhase && lastWasOvershoot
                    let resFloor = max(0.10, 0.30 * currentResScale)
                    let atFloor  = currentQ <= resFloor && lastWasOvershoot
                    // Only drop resolution when bracketHiVirtual is true (no real overshoot
                    // has been measured yet) OR when we're at the quality floor.
                    // When bracketHiVirtual is false we have confirmed that the target size IS
                    // achievable at this resolution — the answer lies in [loQ, hiQ].
                    // Dropping resolution would throw away a valid bracket and produce a
                    // lower-quality encode unnecessarily.
                    guard atFloor || (phaseExhausted && bracketHiVirtual) else { break }

                    let qBefore = currentQ
                    currentResScale *= 0.5
                    phaseNumber     += 1
                    roundInPhase     = 0
                    bracketLoQ = 0.10; bracketLoSize = 1.0
                    let scaledEst = sourceSizeEstimate * currentResScale * currentResScale
                    bracketHiQ = 1.0; bracketHiSize = max(hardCap * 3.0, scaledEst)
                    loStuckCount = 0; hiStuckCount = 0
                    prevRoundBestBytes = 0
                    bracketHiVirtual = true       // new phase → hi bracket is virtual again
                    lastRoundAllUndershoot = false

                    let refBytes      = finalMB > 0 ? finalMB * 1_000_000 : effectiveBytes * 3
                    let impliedTarget = effectiveBytes / 0.25
                    let sizeRatio     = impliedTarget / refBytes
                    currentQ          = min(0.95, max(0.31, qBefore * pow(sizeRatio, 0.5)))

                    let newW = Int(naturalSize.width  * currentResScale)
                    let newH = Int(naturalSize.height * currentResScale)
                    EncoderSupport.log.info("Pre-round gate: \(atFloor ? "q at floor" : "phase exhausted") → \(newW)×\(newH) scale=\(String(format:"%.3f",currentResScale)) q \(String(format:"%.3f",qBefore)) → \(String(format:"%.3f",currentQ))")
                    droppedResolution = true
                }

                let bracketWidth     = (bracketHiQ ?? 1.0) - (bracketLoQ ?? 0.0)
                let bracketConverged = bracketLoQ != nil && bracketHiQ != nil
                                    && bracketWidth < 0.008 && totalPassCount > 0
                let qAtCeiling       = currentQ >= 0.95
                let stalledAtTop     = qAtCeiling && totalPassCount > hwSlots
                                    && abs(finalMB * 1_000_000 - prevRoundBestBytes) < 50_000

                if !droppedResolution {
                    // Exit on phase exhaustion only when the hi bracket is still virtual —
                    // meaning we never found a real overshoot and can't prove the target is
                    // reachable at this resolution.  When bracketHiVirtual is false, let RF
                    // keep converging; bracketConverged or the hard pass cap will stop it.
                    if bracketHiVirtual && roundInPhase >= maxRoundsPerPhase && lastWasOvershoot { break outerLoop }
                    if stalledAtTop {
                        EncoderSupport.log.info("Pre-round gate: q at ceiling and stalled — source is smaller than target, accepting \(String(format:"%.2f",finalMB)) MB")
                        break outerLoop
                    }
                    // Source is smaller than target: the hi bracket has never been updated by a
                    // real overshoot (still the virtual seed), and the entire last round was
                    // undershoots with the lo bracket already near q=1.0.  No matter how high
                    // we push q, the encoder can't produce a larger file.
                    if bracketHiVirtual && lastRoundAllUndershoot && (bracketLoQ ?? 0) >= 0.90 {
                        EncoderSupport.log.info("Pre-round gate: source is smaller than target (best \(String(format:"%.2f",bestUndershootMB/1_000_000)) MB at q=\(String(format:"%.3f",bracketLoQ ?? 0))) — accepting")
                        break outerLoop
                    }
                    if bracketConverged {
                        EncoderSupport.log.info("Pre-round gate: bracket converged (width \(String(format:"%.4f",bracketWidth))) — accepting best undershoot \(String(format:"%.2f",bestUndershootMB / 1_000_000)) MB")
                        break outerLoop
                    }
                    if totalPassCount >= 16 {
                        EncoderSupport.log.info("Pre-round gate: hard pass cap (\(totalPassCount)) — accepting best result")
                        break outerLoop
                    }
                }

                roundInPhase += 1

                // ── Generate candidate q values ───────────────────────────────
                let loQ = bracketLoQ ?? 0.10
                let hiQ = bracketHiQ ?? 1.0
                let candidates: [Double]
                if totalPassCount == 0 {
                    // First probe of the entire encode: use initialQ derived from the source
                    // bitrate rather than the RF formula.  The seeded bracket has bracketHiSize
                    // = max(3× target, full source size), which makes the target look like a
                    // small fraction of the range and drags the first RF probe far too low
                    // (e.g. q=0.40 when q=0.60 would be the right neighbourhood).  initialQ
                    // is already computed from the compression ratio and is a much better seed.
                    candidates = [min(0.95, max(0.10, initialQ))]
                } else if hwSlots == 1 {
                    // Regula Falsi interpolation for single-slot machines.
                    // When the hi bracket is still virtual (no real overshoot measured yet) and
                    // we've had 2+ consecutive all-undershoot rounds, RF keeps interpolating low
                    // because it anchors against an unrealistically large size estimate.  Force
                    // a bisection toward q=1.0 instead so we quickly get a real hi measurement.
                    if bracketHiVirtual && loStuckCount >= 2 {
                        let bisect = (loQ + 1.0) / 2.0
                        let guard_ = max(0.001, (1.0 - loQ) * 0.05)
                        candidates = [min(0.95, max(loQ + guard_, bisect))]
                        EncoderSupport.log.info("  bracket hi virtual + stalled — bisecting to q=\(String(format:"%.3f",candidates[0]))")
                    } else if bracketHiSize > bracketLoSize {
                        // q→size is approximately exponential for HEVC VBR, so linear
                        // interpolation between bracket endpoints systematically undershoots
                        // on a convex curve.  Working in log-size space — where the
                        // exponential becomes linear — gives much more accurate interpolation
                        // and cuts the number of passes needed by 1–2 on wide brackets.
                        // Only use log-space when both endpoints are real measurements;
                        // the 1-byte seed makes log(bracketLoSize) = 0 which collapses t to 1.
                        let t: Double
                        if !bracketHiVirtual && bracketLoSize > hardCap * 0.01 {
                            let logLo  = log(bracketLoSize)
                            let logHi  = log(bracketHiSize)
                            let logCap = log(hardCap)
                            t = (logCap - logLo) / (logHi - logLo)
                        } else {
                            t = (hardCap - bracketLoSize) / (bracketHiSize - bracketLoSize)
                        }
                        let interp = loQ + t * (hiQ - loQ)
                        let guard_ = max(0.001, (hiQ - loQ) * 0.05)
                        candidates = [min(hiQ - guard_, max(loQ + guard_, interp))]
                    } else {
                        let ratio = effectiveBytes / max(1.0, finalMB > 0 ? finalMB * 1_000_000 : effectiveBytes * 2.0)
                        candidates = [min(0.95, max(0.10, currentQ * ratio))]
                    }
                } else {
                    // N > 1: evenly divide bracket into N+1 segments, probe at each division.
                    // With N=3 and bracket [0.30, 0.70]: probes at 0.40, 0.50, 0.60.
                    // After one round the bracket collapses to at most 1/(N+1) of its width.
                    let step = (hiQ - loQ) / Double(hwSlots + 1)
                    candidates = (1...hwSlots).map { i in loQ + step * Double(i) }
                }

                let encW = max(2, Int(naturalSize.width  * currentResScale))
                let encH = max(2, Int(naturalSize.height * currentResScale))

                EncoderSupport.log.info("━━ Round \(roundInPhase) [phase \(phaseNumber)/\(maxPhases) slots=\(hwSlots)] q=[\(candidates.map { String(format:"%.3f",$0) }.joined(separator:","))] bracket=[\(String(format:"%.3f",loQ)),\(String(format:"%.3f",hiQ))]")

                publishProgress(EncodingProgress(
                    framesEncoded: 0, totalFrames: totalFrames,
                    elapsedSeconds: Date().timeIntervalSince(startDate),
                    isHardwareAccelerated: hwAvailable,
                    passNumber: totalPassCount + 1,
                    totalPasses: maxRoundsPerPhase * maxPhases * hwSlots,
                    resolutionScale: currentResScale,
                    currentQ: candidates[0],
                    audioBitrate: Int(fixedAudioBps / 1000),
                    encodeWidth: encW, encodeHeight: encH
                ))

                // ── Run N passes in parallel ───────────────────────────────────
                var roundResults: [PassResult] = []
                let roundStart = Date()

                try await withThrowingTaskGroup(of: PassResult.self) { group in
                    for (slotIdx, q) in candidates.enumerated() {
                        let passNum = totalPassCount + slotIdx + 1
                        let workURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent("quash_work_\(encodeID.uuidString)_\(slotIdx).mp4")
                        let abortInfo = AbortInfo()
                        let params = PipelineParams(
                            config:          config,
                            outputURL:       workURL,
                            qualityQ:        q,
                            audioBps:        fixedAudioBps,
                            naturalSize:     naturalSize,
                            resolutionScale: currentResScale,
                            fpsInt:          fpsInt,
                            keyInterval:     VideoEncoder.keyInterval,
                            totalFrames:     totalFrames,
                            hwAvail:         hwAvailable,
                            cancelFlag:      cancelFlag,
                            startDate:       roundStart,
                            passNumber:      passNum,
                            totalPasses:     maxRoundsPerPhase * maxPhases * hwSlots,
                            hardCap:         hardCap,
                            abortInfo:       abortInfo,
                            durationSeconds: duration
                        )
                        // Only slot 0 drives the UI progress bar to avoid concurrent writes
                        let drivesUI = slotIdx == 0

                        group.addTask(priority: .utility) {
                            try await VideoEncoder.runPipeline(params: params) { p in
                                if drivesUI {
                                    publishProgress(EncodingProgress(
                                        framesEncoded: p.framesEncoded,
                                        totalFrames: totalFrames,
                                        elapsedSeconds: Date().timeIntervalSince(startDate),
                                        estimatedSecondsRemaining: p.estimatedSecondsRemaining,
                                        isHardwareAccelerated: hwAvailable,
                                        passNumber: passNum,
                                        totalPasses: maxRoundsPerPhase * maxPhases * hwSlots,
                                        resolutionScale: currentResScale,
                                        currentFPS: p.currentFPS,
                                        currentQ: q,
                                        audioBitrate: Int(fixedAudioBps / 1000),
                                        encodeWidth: encW, encodeHeight: encH
                                    ))
                                }
                            }
                            let abort = abortInfo.read()
                            let bytes: Double
                            if abort.abortedEarly && abort.framesAtAbort > 0 {
                                let frac = Double(abort.framesAtAbort) / Double(max(1, totalFrames))
                                let proj = Double(abort.rawBytesAtAbort) / frac
                                EncoderSupport.log.info("[Pass \(passNum)] aborted at \(abort.framesAtAbort)/\(totalFrames), projected=\(String(format:"%.2f",proj/1_000_000)) MB")
                                bytes = proj
                            } else if let attrs = try? FileManager.default.attributesOfItem(atPath: workURL.path) {
                                bytes = Double((attrs[.size] as? Int64) ?? 0)
                            } else {
                                bytes = 0
                            }
                            return PassResult(q: q, bytes: bytes, workURL: workURL, slotIdx: slotIdx)
                        }
                    }
                    for try await result in group { roundResults.append(result) }
                }

                totalPassCount += candidates.count
                if cancelFlag.cancelled { break outerLoop }

                // ── Process round results ──────────────────────────────────────
                roundResults.sort { $0.q < $1.q }

                var roundNewLoQ:  Double? = nil;  var roundNewLoSize: Double = 0
                var roundNewHiQ:  Double? = nil;  var roundNewHiSize: Double = Double.infinity
                var allOvershoot  = true;         var allUndershoot  = true

                for result in roundResults {
                    let isOvershoot = result.bytes > hardCap
                    let mb  = result.bytes / 1_000_000
                    let pct = ((result.bytes / targetBytes) - 1.0) * 100
                    EncoderSupport.log.info("  q=\(String(format:"%.3f",result.q)) → \(String(format:"%.2f",mb)) MB (\(String(format:"%+.1f",pct))%%) \(isOvershoot ? "OVER" : "under")")

                    if isOvershoot {
                        allUndershoot = false
                        if roundNewHiQ == nil || result.q < roundNewHiQ! {
                            roundNewHiQ = result.q; roundNewHiSize = result.bytes
                        }
                        try? FileManager.default.removeItem(at: result.workURL)
                    } else {
                        allOvershoot = false
                        if roundNewLoQ == nil || result.q > roundNewLoQ! {
                            roundNewLoQ = result.q; roundNewLoSize = result.bytes
                        }
                        if result.bytes > bestUndershootMB {
                            let tmpURL = AppDelegate.tmpBestURL(id: encodeID)
                            try? FileManager.default.removeItem(at: tmpURL)
                            if EncoderSupport.cloneFile(from: result.workURL, to: tmpURL) {
                                bestUndershootURL   = tmpURL
                                bestUndershootMB    = result.bytes
                                bestUndershootScale = currentResScale
                                EncoderSupport.log.info("  → saved best undershoot: \(String(format:"%.2f",result.bytes/1_000_000)) MB")
                            }
                        }
                        try? FileManager.default.removeItem(at: result.workURL)
                    }
                }

                // Tighten bracket from round results
                if let lq = roundNewLoQ { bracketLoQ = lq; bracketLoSize = roundNewLoSize }
                if let hq = roundNewHiQ {
                    bracketHiQ = hq; bracketHiSize = roundNewHiSize
                    bracketHiVirtual = false   // a real overshoot measurement replaced the seed
                }

                // Illinois modification: stagnation on one side → halve the other's estimate.
                // Only applied when both bracket endpoints have real measurements.
                // When bracketHiVirtual is true the hi side is still the un-measured seed;
                // halving it would push RF too aggressively and cause wild overshoots.
                // In that case the bisection logic in candidate generation handles stagnation.
                if allOvershoot {
                    hiStuckCount += 1; loStuckCount = 0
                    if hiStuckCount >= 2 {
                        let halved = bracketLoSize * 0.5
                        if halved < bracketHiSize { bracketLoSize = halved }
                    }
                } else if allUndershoot {
                    loStuckCount += 1; hiStuckCount = 0
                    if loStuckCount >= 2 && !bracketHiVirtual && bracketHiQ != nil {
                        // Illinois: hi side has a real measurement — safe to halve its estimate
                        let halved = bracketHiSize * 0.5
                        if halved > bracketLoSize { bracketHiSize = halved }
                    }
                } else {
                    loStuckCount = 0; hiStuckCount = 0
                }

                lastRoundAllUndershoot = allUndershoot

                // Update tracking for next pre-round gate
                prevRoundBestBytes = finalMB * 1_000_000
                if let closest = roundResults.min(by: { abs($0.bytes - hardCap) < abs($1.bytes - hardCap) }) {
                    finalMB       = closest.bytes / 1_000_000
                    finalResScale = currentResScale
                    currentQ      = closest.q
                }

                // ── Success check ──────────────────────────────────────────────
                if roundResults.contains(where: { $0.bytes >= softFloor && $0.bytes <= hardCap }) {
                    if let hit = roundResults.first(where: { $0.bytes >= softFloor && $0.bytes <= hardCap }) {
                        EncoderSupport.log.info("✓ Within budget — q=\(String(format:"%.3f",hit.q)) \(String(format:"%.2f",hit.bytes/1_000_000)) MB")
                    }
                    break outerLoop
                }
            }

            // ── Post-loop: handle cancel ───────────────────────────────────────
            if cancelFlag.cancelled {
                for i in 0..<hwSlots {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("quash_work_\(encodeID.uuidString)_\(i).mp4")
                    try? FileManager.default.removeItem(at: url)
                }
                if let tmp = bestUndershootURL, FileManager.default.fileExists(atPath: tmp.path) {
                    let savedMB = bestUndershootMB / 1_000_000
                    do {
                        try? FileManager.default.removeItem(at: config.outputURL)
                        try EncoderSupport.copyFile(from: tmp, to: config.outputURL)
                        try? FileManager.default.removeItem(at: tmp)
                        EncoderSupport.log.info("Cancel: saved best undershoot \(String(format:"%.2f",savedMB)) MB → \(config.outputURL.lastPathComponent)")
                        publishState(.done(.cancelledWithResult(outputURL: config.outputURL, sizeMB: savedMB)))
                    } catch {
                        try? FileManager.default.removeItem(at: tmp)
                        EncoderSupport.log.error("Cancel: failed to save undershoot — \(error.localizedDescription)")
                        publishState(.done(.cancelled))
                        return
                    }
                } else {
                    if let tmp = bestUndershootURL { try? FileManager.default.removeItem(at: tmp) }
                    publishState(.done(.cancelled))
                }
                return
            }

            // ── Copy best result to final destination ──────────────────────────
            guard let srcURL = bestUndershootURL,
                  FileManager.default.fileExists(atPath: srcURL.path) else {
                throw EncoderError.outputMissing
            }

            EncoderSupport.log.info("Copying result to destination…")
            publishProgress(EncodingProgress(
                elapsedSeconds: Date().timeIntervalSince(startDate),
                isHardwareAccelerated: hwAvailable,
                isCopying: true, copyProgress: 0
            ))

            // Write to the configured output path.
            // Directory-level sandbox access is granted before encoding starts
            // (BatchQueue resolves the outputDirectoryBookmark via NSOpenPanel).
            try EncoderSupport.copyFile(from: srcURL, to: config.outputURL) { pct in
                publishProgress(EncodingProgress(
                    elapsedSeconds: Date().timeIntervalSince(startDate),
                    isHardwareAccelerated: hwAvailable,
                    isCopying: true, copyProgress: pct
                ))
            }
            let finalOutputURL = config.outputURL
            try? FileManager.default.removeItem(at: srcURL)

            let finalAttrs  = try FileManager.default.attributesOfItem(atPath: finalOutputURL.path)
            let finalOnDisk = Double((finalAttrs[.size] as? Int64) ?? 0) / 1_000_000
            let wallTime    = Date().timeIntervalSince(startDate)
            EncoderSupport.log.info("━━━ Done — on-disk: \(String(format:"%.2f",finalOnDisk)) MB in \(String(format:"%.1f",wallTime))s (target: \(String(format:"%.2f",config.targetFileSizeMB)) MB)")
            if finalOnDisk > config.targetFileSizeMB {
                EncoderSupport.log.warning("⚠️ \(String(format:"%.2f",finalOnDisk)) MB exceeds target \(String(format:"%.2f",config.targetFileSizeMB)) MB")
            }
            publishState(.done(.success(outputURL: finalOutputURL,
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

            // Track whether any I/O was performed this iteration.
            // If nothing is ready, sleep to avoid a hot spin.
            // NOTE: the original condition `!videoDone && !writerVideo.isReadyForMoreMediaData
            //       && !audioDone && !(writerAudio?.isReadyForMoreMediaData ?? true)` had two bugs:
            //   1. !(nil ?? true) = false → sleep never fires when there is no audio track.
            //   2. After audio drains, !audioDone = false → sleep never fires while waiting
            //      for the final video frames.
            // With N parallel passes sharing the hardware encoder these hot spins saturate
            // all CPU cores and starve the encoder, explaining the fps drop from 60 → 10.
            var didWork = false

            if !videoDone && writerVideo.isReadyForMoreMediaData {
                if let sample = readerVideo.copyNextSampleBuffer() {
                    if !writerVideo.append(sample) {
                        EncoderSupport.log.error("[Pass \(params.passNumber)] Video append failed @ \(frames): \(writer.error?.localizedDescription ?? "?")")
                    }
                    frames += 1
                    didWork = true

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

                        // ── Early-abort ───────────────────────────────────────
                        // Two conditions — either is sufficient to abort:
                        //   A. On-disk bytes already exceed hardCap: the partial file
                        //      is already over budget; it can only grow from here.
                        //   B. Proportional projection: (on-disk bytes / encoded fraction)
                        //      estimates the final file size. Abort when the projection
                        //      is >150% of hardCap and at least 10% of frames are done.
                        //      This catches moderate overshoots (1.1x–2x) that condition A
                        //      would miss because the partial file only reaches hardCap
                        //      after >67% of frames are encoded (where pctRemaining ≤ 0.33).
                        let framesRemaining  = params.totalFrames - frames
                        let pctRemaining     = Double(framesRemaining) / Double(params.totalFrames)
                        let encodedFraction  = Double(frames) / Double(params.totalFrames)

                        if pctRemaining > 0.05,   // at least 5% of frames remaining (worth aborting)
                           let attrs = try? FileManager.default.attributesOfItem(atPath: params.outputURL.path),
                           let currentBytes = attrs[.size] as? Int64, currentBytes > 0 {

                            let alreadyOver = Double(currentBytes) > params.hardCap
                            // Projection is only reliable once enough of the video is encoded.
                            // Requiring 40% avoids false aborts from high-complexity opening
                            // segments that skew the running average.  The 2× multiplier
                            // reserves early-abort for clear-cut cases; borderline overshoots
                            // run to completion and give the bracket a real measurement.
                            let projected   = encodedFraction >= 0.40
                                ? Double(currentBytes) / encodedFraction
                                : Double.infinity
                            let projectedOver = encodedFraction >= 0.40 && projected > params.hardCap * 2.0

                            if alreadyOver || projectedOver {
                                let tag = alreadyOver ? "over" : "projected"
                                EncoderSupport.log.info("[Pass \(params.passNumber)] Early abort (\(tag)): current=\(String(format:"%.2f",Double(currentBytes)/1_000_000))MB projected=\(String(format:"%.2f",projected/1_000_000))MB cap=\(String(format:"%.2f",params.hardCap/1_000_000))MB \(String(format:"%.0f",pctRemaining*100))%% remaining")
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
                    didWork = true
                }
            }

            if !audioDone, let ra = readerAudio, let wa = writerAudio {
                if wa.isReadyForMoreMediaData {
                    if let sample = ra.copyNextSampleBuffer() {
                        if !wa.append(sample) {
                            EncoderSupport.log.error("[Pass \(params.passNumber)] Audio append failed: \(writer.error?.localizedDescription ?? "?")")
                        }
                        didWork = true
                    } else {
                        EncoderSupport.log.info("[Pass \(params.passNumber)] Audio drained")
                        wa.markAsFinished(); audioDone = true
                        didWork = true
                    }
                }
            }

            // Sleep when neither track had data ready, regardless of which tracks are
            // present or whether audio has finished. This replaces the previous narrow
            // condition that left no-audio content and post-audio-drain video in a hot spin.
            if !didWork {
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
