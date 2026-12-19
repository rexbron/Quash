import Foundation

/// The decision-making half of the encoder: which quality values to try, how to
/// narrow the search, when to drop resolution, and when to stop.
///
/// Pure logic — no files, no AVFoundation, no concurrency — so every rule can be
/// unit-tested against simulated encoders. `VideoEncoder.encodeBody` drives it:
///
///     var search = SizeSearch(...)
///     while case .encode(let qualities, let scale) = search.nextStep() {
///         let sizes = encode(qualities, at: scale)       // real passes
///         search.record(sizes)                            // may set a new `best`
///     }
///
/// Background (see AGENTS.md): HEVC output size grows monotonically and roughly
/// exponentially with the VBR quality `q`, in steps of about 0.02 (quantiser levels).
/// The search is a round-based Regula Falsi on q, Illinois-modified, interpolating
/// in log-size space once both bracket ends are real measurements.
nonisolated struct SizeSearch {

    /// One measured pass.
    struct Attempt: Equatable, Sendable {
        let q:     Double
        let bytes: Double
        let scale: Double
    }

    enum Step: Equatable, Sendable {
        /// Run one pass per quality value, at this resolution scale.
        case encode(qualities: [Double], scale: Double)
        /// Stop. Deliver `best` if there is one.
        case finished(Reason)
    }

    enum Reason: Equatable, Sendable {
        case hit                // a pass landed in [softFloor, cap]
        case converged          // bracket narrower than the encoder can resolve
        case passCap            // pass budget used up
        case sourceSmaller      // even the highest quality can't fill the target
        case unreachable        // overshoots even at the lowest quality and resolution
    }

    // MARK: Configuration

    /// Largest acceptable output, in bytes.
    let cap: Double
    /// Outputs at or above this are good enough to stop (90% of `cap`).
    let softFloor: Double
    let initialQ: Double
    let allowResolutionReduce: Bool
    /// Parallel passes per round (hardware encode engines).
    let slots: Int

    static let minQ          = 0.10
    static let maxProbeQ     = 0.95
    static let maxPhases     = 4        // scales 1, ½, ¼, ⅛
    static let maxTotalPasses = 16
    static let convergedWidth = 0.008

    // MARK: State

    /// Best (largest) under-cap result so far — the file to deliver.
    private(set) var best: Attempt?
    /// Smallest result measured — reported when the target is unreachable.
    private(set) var smallest: Attempt?
    private(set) var passCount = 0
    private(set) var round = 0
    private(set) var scale = 1.0

    private var currentQ: Double
    private var phase = 1
    private var closestBytes = 0.0          // result closest to cap in the last round (0 = none yet)
    private var prevClosestBytes = 0.0
    private let sourceSizeEstimate: Double

    private var loQ = SizeSearch.minQ, loBytes = 1.0      // 1-byte seed until a real undershoot
    private var hiQ = 1.0, hiBytes: Double                // virtual seed until a real overshoot
    private var hiVirtual = true
    private var loStuck = 0, hiStuck = 0
    private var lastRoundAllUnder = false
    private var hitBand = false

    /// - Parameters:
    ///   - cap: largest acceptable output in bytes.
    ///   - initialQ: first quality to try (from the compression ratio).
    ///   - sourceBytes: estimated size of the source video stream, seeds the virtual hi end.
    init(cap: Double, initialQ: Double, sourceBytes: Double,
         allowResolutionReduce: Bool, slots: Int) {
        self.cap = cap
        self.softFloor = cap * 0.90
        self.initialQ = initialQ
        self.allowResolutionReduce = allowResolutionReduce
        self.slots = max(1, slots)
        self.currentQ = initialQ
        self.sourceSizeEstimate = max(cap * 3.0, sourceBytes)
        self.hiBytes = sourceSizeEstimate
    }

    // MARK: Driving

    /// What to do next. Call again after each `record`.
    mutating func nextStep() -> Step {
        if hitBand { return .finished(.hit) }

        let lastWasOvershoot = closestBytes > cap
        var droppedResolution = false
        let maxRoundsPerPhase = 6
        while allowResolutionReduce && phase < Self.maxPhases {
            let phaseExhausted = roundInPhase >= maxRoundsPerPhase && lastWasOvershoot
            let resFloor = max(Self.minQ, 0.30 * scale)
            let atFloor  = currentQ <= resFloor && lastWasOvershoot
            guard atFloor || (phaseExhausted && hiVirtual) else { break }

            let qBefore = currentQ
            scale *= 0.5
            phase += 1
            roundInPhase = 0
            loQ = Self.minQ; loBytes = 1.0
            hiQ = 1.0; hiBytes = max(cap * 3.0, sourceSizeEstimate * scale * scale)
            loStuck = 0; hiStuck = 0
            prevClosestBytes = 0
            hiVirtual = true
            lastRoundAllUnder = false

            let refBytes = closestBytes > 0 ? closestBytes : cap * 3
            currentQ = min(0.95, max(0.31, qBefore * pow((cap / 0.25) / refBytes, 0.5)))
            EncoderSupport.log.info("Pre-round gate: \(atFloor ? "q at floor" : "phase exhausted") → scale=\(String(format:"%.3f",scale)) q \(String(format:"%.3f",qBefore)) → \(String(format:"%.3f",currentQ))")
            droppedResolution = true
        }

        if !droppedResolution {
            let width = hiQ - loQ
            let stalledAtTop = currentQ >= 0.95 && passCount > slots
                            && abs(closestBytes - prevClosestBytes) < 50_000
            if hiVirtual && roundInPhase >= maxRoundsPerPhase && lastWasOvershoot { return .finished(.passCap) }
            if stalledAtTop {
                EncoderSupport.log.info("Pre-round gate: q at ceiling and stalled — source is smaller than target")
                return .finished(.sourceSmaller)
            }
            if hiVirtual && lastRoundAllUnder && loQ >= 0.90 {
                EncoderSupport.log.info("Pre-round gate: source is smaller than target (q=\(String(format:"%.3f",loQ)))")
                return .finished(.sourceSmaller)
            }
            if width < Self.convergedWidth && passCount > 0 {
                EncoderSupport.log.info("Pre-round gate: bracket converged (width \(String(format:"%.4f",width)))")
                return .finished(.converged)
            }
            if passCount >= Self.maxTotalPasses {
                EncoderSupport.log.info("Pre-round gate: hard pass cap (\(passCount))")
                return .finished(.passCap)
            }
        }

        roundInPhase += 1
        round += 1
        return .encode(qualities: candidates(), scale: scale)
    }

    private var roundInPhase = 0

    private func candidates() -> [Double] {
        if passCount == 0 {
            // First probe: initialQ from the compression ratio. RF against the virtual
            // hi seed would drag it far too low.
            return [min(Self.maxProbeQ, max(Self.minQ, initialQ))]
        }
        if slots > 1 {
            // Divide the bracket into slots+1 segments and probe each division, so one
            // round collapses it to ≤ 1/(slots+1) of its width.
            let step = (hiQ - loQ) / Double(slots + 1)
            return (1...slots).map { loQ + step * Double($0) }
        }
        if hiVirtual && loStuck >= 2 {
            // RF keeps interpolating low against the virtual hi estimate. Bisect toward
            // q=1.0 to force a real hi measurement.
            let margin = max(0.001, (1.0 - loQ) * 0.05)
            return [min(Self.maxProbeQ, max(loQ + margin, (loQ + 1.0) / 2.0))]
        }
        if hiBytes > loBytes {
            // q→size is roughly exponential: with two real ends, interpolate in log space.
            // (The 1-byte lo seed would collapse log-space t to 1, so skip it then.)
            let t: Double
            if !hiVirtual && loBytes > cap * 0.01 {
                t = (log(cap) - log(loBytes)) / (log(hiBytes) - log(loBytes))
            } else {
                t = (cap - loBytes) / (hiBytes - loBytes)
            }
            let margin = max(0.001, (hiQ - loQ) * 0.05)
            return [min(hiQ - margin, max(loQ + margin, loQ + t * (hiQ - loQ)))]
        }
        let ratio = cap / max(1.0, closestBytes > 0 ? closestBytes : cap * 2.0)
        return [min(Self.maxProbeQ, max(Self.minQ, currentQ * ratio))]
    }

    /// Record the measured size of each pass from the last `.encode` step.
    /// Returns the new `best` if one of these results replaced it.
    @discardableResult
    mutating func record(_ results: [(q: Double, bytes: Double)]) -> Attempt? {
        let sorted = results.sorted { $0.q < $1.q }
        passCount += sorted.count

        var newLo: Attempt? = nil      // highest-q undershoot
        var newHi: Attempt? = nil      // lowest-q overshoot
        var newBest: Attempt? = nil
        for r in sorted {
            let attempt = Attempt(q: r.q, bytes: r.bytes, scale: scale)
            if smallest == nil || r.bytes < smallest!.bytes { smallest = attempt }
            if r.bytes > cap {
                if newHi == nil { newHi = attempt }
            } else {
                newLo = attempt
                if r.bytes > (best?.bytes ?? 0) { best = attempt; newBest = attempt }
            }
        }

        if let lo = newLo { loQ = lo.q; loBytes = lo.bytes }
        if let hi = newHi { hiQ = hi.q; hiBytes = hi.bytes; hiVirtual = false }

        // Illinois: when a round lands entirely on one side, adjust the retained end.
        let allOver = newLo == nil, allUnder = newHi == nil
        if allOver {
            hiStuck += 1; loStuck = 0
            if hiStuck >= 2 && loBytes * 0.5 < hiBytes { loBytes *= 0.5 }
        } else if allUnder {
            loStuck += 1; hiStuck = 0
            if loStuck >= 2 && !hiVirtual && hiBytes * 0.5 > loBytes { hiBytes *= 0.5 }
        } else {
            loStuck = 0; hiStuck = 0
        }
        lastRoundAllUnder = allUnder

        prevClosestBytes = closestBytes
        if let closest = sorted.min(by: { abs($0.bytes - cap) < abs($1.bytes - cap) }) {
            closestBytes = closest.bytes
            currentQ = closest.q
        }
        hitBand = sorted.contains { $0.bytes >= softFloor && $0.bytes <= cap }
        return newBest
    }
}
