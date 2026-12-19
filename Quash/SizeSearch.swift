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
        case unreachable        // nothing fit: overshoots even at the lowest quality and scale
    }

    // MARK: Configuration

    /// Largest acceptable output file, in bytes: the user's target. Measured sizes
    /// are whole files, container included, so compare them with the real target.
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
    private var loVirtual = true
    private var hiQ = 1.0, hiBytes: Double                // virtual seed until a real overshoot
    private var hiVirtual = true
    private var loStuck = 0, hiStuck = 0
    private var lastRoundAllUnder = false
    private var hitBand = false
    private var lastWasOvershoot: Bool { closestBytes > cap }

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

        // Drop resolution once the last round overshot at (or below) the quality floor
        // for this scale. Below ~0.30 at full size the picture falls apart, so a smaller
        // frame at higher quality looks better. At ¼ scale and below the floor is minQ
        // itself, reached by the lo-floor probe at minQ + 0.001.
        let resFloor = max(Self.minQ, 0.30 * scale)
        let atFloor = currentQ <= max(resFloor, Self.minQ + 0.0011) && lastWasOvershoot
        if allowResolutionReduce && phase < Self.maxPhases && atFloor {
            scale *= 0.5
            phase += 1
            loQ = Self.minQ; loBytes = 1.0; loVirtual = true
            hiQ = 1.0; hiBytes = max(cap * 3.0, sourceSizeEstimate * scale * scale); hiVirtual = true
            loStuck = 0; hiStuck = 0
            prevClosestBytes = 0
            lastRoundAllUnder = false
            EncoderSupport.log.info("Pre-round gate: q \(String(format:"%.3f",currentQ)) at floor → scale=\(String(format:"%.3f",scale))")
        } else {
            // A real overshoot at the lowest quality: nothing at this scale can fit.
            if !hiVirtual && hiQ <= Self.minQ + 0.0011 {
                EncoderSupport.log.info("Pre-round gate: overshoots at the lowest quality")
                return finish(.unreachable)
            }
            let stalledAtTop = currentQ >= 0.95 && passCount > slots
                            && abs(closestBytes - prevClosestBytes) < 50_000
            if stalledAtTop {
                EncoderSupport.log.info("Pre-round gate: q at ceiling and stalled — source is smaller than target")
                return finish(.sourceSmaller)
            }
            if hiVirtual && lastRoundAllUnder && loQ >= 0.90 {
                EncoderSupport.log.info("Pre-round gate: source is smaller than target (q=\(String(format:"%.3f",loQ)))")
                return finish(.sourceSmaller)
            }
            let width = hiQ - loQ
            if width < Self.convergedWidth && passCount > 0 {
                EncoderSupport.log.info("Pre-round gate: bracket converged (width \(String(format:"%.4f",width)))")
                return finish(.converged)
            }
            if passCount >= Self.maxTotalPasses {
                EncoderSupport.log.info("Pre-round gate: hard pass cap (\(passCount))")
                return finish(.passCap)
            }
        }

        round += 1
        return .encode(qualities: candidates(), scale: scale)
    }

    /// Any stop without an under-cap result means the target couldn't be reached.
    private func finish(_ reason: Reason) -> Step {
        .finished(best == nil ? .unreachable : reason)
    }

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
        if loVirtual && hiStuck >= 1 {
            // Every pass so far overshot. Against the 1-byte lo seed, regula falsi only
            // creeps down from above, so measure the lowest quality directly: either it
            // fits (and becomes a real lo end) or the target is unreachable here.
            return [loQ + 0.001]
        }
        if hiVirtual && loStuck >= 2 {
            // RF keeps interpolating low against the virtual hi estimate. Bisect toward
            // q=1.0 to force a real hi measurement.
            let margin = max(0.001, (1.0 - loQ) * 0.05)
            return [min(Self.maxProbeQ, max(loQ + margin, (loQ + 1.0) / 2.0))]
        }
        // Regula falsi. hiBytes > cap ≥ loBytes always holds, so t is in (0, 1].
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

        if let lo = newLo { loQ = lo.q; loBytes = lo.bytes; loVirtual = false }
        if let hi = newHi { hiQ = hi.q; hiBytes = hi.bytes; hiVirtual = false }

        // Illinois: when rounds keep landing on one side, halve the retained end's
        // error in log space (pull its size toward the cap) so the next interpolation
        // jumps further. The seeds are left alone: the lo-floor probe and the bisection
        // toward q = 1.0 handle those.
        let allOver = newLo == nil, allUnder = newHi == nil
        if allOver {
            hiStuck += 1; loStuck = 0
            if hiStuck >= 2 && loBytes > cap * 0.01 { loBytes = (loBytes * cap).squareRoot() }
        } else if allUnder {
            loStuck += 1; hiStuck = 0
            if loStuck >= 2 && !hiVirtual { hiBytes = (hiBytes * cap).squareRoot() }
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
