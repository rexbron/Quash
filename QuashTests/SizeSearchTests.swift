import Foundation
import Testing
@testable import Quash

/// A simulated encoder: size grows exponentially with q, quantised to the ~0.02
/// steps measured on Apple's HEVC encoders, and with the square of the scale.
struct SimulatedEncoder: CustomStringConvertible {
    /// Size at q = 0.5, full resolution, as a multiple of the cap.
    let ratio: Double
    /// Growth rate (measured: hardware ≈ 2.9, software ≈ 1.6).
    let k: Double
    let cap: Double
    /// Quality step (0 = continuous).
    var step = 0.02

    /// An encoder whose output equals the cap exactly at `qStar`.
    static func fitting(at qStar: Double, k: Double, cap: Double = 1e6, step: Double = 0.02) -> Self {
        SimulatedEncoder(ratio: exp(k * (0.5 - qStar)), k: k, cap: cap, step: step)
    }

    func bytes(q: Double, scale: Double) -> Double {
        let quantised = step > 0 ? (q / step).rounded() * step : q
        return cap * ratio * exp(k * (quantised - 0.5)) * scale * scale
    }

    var description: String { "ratio \(ratio), k \(k)" }
}

struct SearchRun {
    var reason: SizeSearch.Reason?
    var rounds: [[Double]] = []
    var search: SizeSearch
}

/// Drives a search against `size` until it finishes (or 100 rounds, a runaway guard).
func runSearch(_ search: SizeSearch, size: (Double, Double) -> Double) -> SearchRun {
    var run = SearchRun(search: search)
    for _ in 0..<100 {
        switch run.search.nextStep() {
        case .finished(let reason):
            run.reason = reason
            return run
        case .encode(let qualities, let scale):
            run.rounds.append(qualities)
            run.search.record(qualities.map { (q: $0, bytes: size($0, scale)) })
        }
    }
    return run
}

@Suite("Size search")
struct SizeSearchTests {

    /// A real hardware encode from the log: q 0.616 → +35.9%, 0.476 → +4.4%,
    /// 0.457 → −1.1% of the target. The search used to take exactly that path. It now
    /// probes the lowest quality after the first overshoot, so it visits q values the
    /// log doesn't cover: the curve is log-linear through the logged points and
    /// extrapolated below them.
    @Test("Hits the band on a curve fitted to a logged hardware encode")
    func replayRealLog() throws {
        let target = 800_000.0 / 1.359
        let points: [(q: Double, bytes: Double)] = [(0.457, target * 0.989), (0.476, target * 1.044),
                                                    (0.616, target * 1.359)]
        func size(_ q: Double) -> Double {
            let i = q < points[1].q ? 0 : 1          // segment (extrapolated past the ends)
            let (a, b) = (points[i], points[i + 1])
            let k = log(b.bytes / a.bytes) / (b.q - a.q)
            return a.bytes * exp(k * (q - a.q))
        }

        let run = runSearch(SizeSearch(cap: target, initialQ: 0.616, sourceBytes: 0,
                                       allowResolutionReduce: false, slots: 1)) { q, _ in size(q) }

        #expect(run.rounds.first == [0.616])
        #expect(run.reason == .hit)
        #expect(run.search.passCount <= 5, "\(run.rounds)")
        let best = try #require(run.search.best)
        #expect(best.bytes <= target && best.bytes >= 0.9 * target)
    }

    @Test("First probe uses initialQ, clamped to the probe range")
    func firstProbe() {
        for (initial, expected) in [(0.5, 0.5), (0.99, SizeSearch.maxProbeQ), (0.01, SizeSearch.minQ)] {
            var search = SizeSearch(cap: 1e6, initialQ: initial, sourceBytes: 0,
                                    allowResolutionReduce: false, slots: 4)
            #expect(search.nextStep() == .encode(qualities: [expected], scale: 1.0))
        }
    }

    @Test("Parallel rounds spread probes evenly across the bracket")
    func parallelSpacing() {
        var search = SizeSearch(cap: 1e6, initialQ: 0.5, sourceBytes: 0,
                                allowResolutionReduce: false, slots: 3)
        _ = search.nextStep()
        search.record([(q: 0.5, bytes: 2e6)])          // overshoot: bracket [0.10, 0.5]
        guard case .encode(let qs, _) = search.nextStep() else {
            Issue.record("Expected another round"); return
        }
        #expect(qs.count == 3)
        for (got, want) in zip(qs, [0.2, 0.3, 0.4]) { #expect(abs(got - want) < 1e-9) }
    }

    @Test("Best keeps the largest under-cap result, never an overshoot")
    func bestTracking() {
        var search = SizeSearch(cap: 1e6, initialQ: 0.5, sourceBytes: 0,
                                allowResolutionReduce: false, slots: 3)
        _ = search.nextStep()
        let newBest = search.record([(q: 0.3, bytes: 4e5), (q: 0.4, bytes: 7e5), (q: 0.5, bytes: 1.2e6)])
        #expect(newBest == SizeSearch.Attempt(q: 0.4, bytes: 7e5, scale: 1.0))
        #expect(search.best == newBest)
        #expect(search.smallest?.bytes == 4e5)
        #expect(search.record([(q: 0.35, bytes: 5e5)]) == nil)   // smaller than best: no change
        #expect(search.best == newBest)
    }

    // MARK: Properties over simulated encoders

    static let ratios: [Double]   = [0.005, 0.02, 0.05, 0.1, 0.2, 0.35, 0.5, 1, 2, 4, 8, 20]
    static let ks: [Double]       = [1.6, 2.9]
    static let initialQs: [Double] = [0.30, 0.45, 0.60, 0.75, 0.85]
    static let slotCounts         = [1, 2, 4]

    /// Every combination, run to completion.
    static func allRuns(allowResolutionReduce: Bool) -> [(SimulatedEncoder, Double, Int, SearchRun)] {
        var runs: [(SimulatedEncoder, Double, Int, SearchRun)] = []
        for ratio in ratios { for k in ks { for initialQ in initialQs { for slots in slotCounts {
            let sim = SimulatedEncoder(ratio: ratio, k: k, cap: 1e6)
            let search = SizeSearch(cap: sim.cap, initialQ: initialQ,
                                    sourceBytes: sim.bytes(q: 1.0, scale: 1.0),
                                    allowResolutionReduce: allowResolutionReduce, slots: slots)
            runs.append((sim, initialQ, slots, runSearch(search) { sim.bytes(q: $0, scale: $1) }))
        }}}}
        return runs
    }

    @Test("Never delivers a result over the cap, and always terminates",
          arguments: [false, true])
    func safetyAndTermination(allowResolutionReduce: Bool) {
        for (sim, initialQ, slots, run) in Self.allRuns(allowResolutionReduce: allowResolutionReduce) {
            let label = "\(sim), initialQ \(initialQ), slots \(slots)"
            #expect(run.reason != nil, "did not terminate: \(label)")
            #expect(run.search.passCount <= SizeSearch.maxTotalPasses + slots, "\(run.search.passCount) passes: \(label)")
            if let best = run.search.best {
                #expect(best.bytes <= sim.cap, "best over cap: \(label)")
                #expect(best.bytes == sim.bytes(q: best.q, scale: best.scale), "best not a measured pass: \(label)")
            }
            for q in run.rounds.joined() {
                #expect(q >= SizeSearch.minQ && q <= 1.0, "probe out of range \(q): \(label)")
            }
        }
    }

    /// The smallest file the encoder can make: lowest quality at the lowest scale allowed.
    static func reachable(_ sim: SimulatedEncoder, allowResolutionReduce: Bool) -> Bool {
        sim.bytes(q: SizeSearch.minQ, scale: allowResolutionReduce ? 0.125 : 1.0) <= sim.cap
    }

    @Test("Delivers a result whenever the target is reachable", arguments: [false, true])
    func deliversWhenReachable(allowResolutionReduce: Bool) {
        for (sim, initialQ, slots, run) in Self.allRuns(allowResolutionReduce: allowResolutionReduce)
        where Self.reachable(sim, allowResolutionReduce: allowResolutionReduce) {
            #expect(run.search.best != nil,
                    "no output (\(String(describing: run.reason)), \(run.search.passCount) passes): \(sim), initialQ \(initialQ), slots \(slots)")
        }
    }

    @Test("Reports .unreachable when even the smallest encode overshoots", arguments: [false, true])
    func reportsUnreachable(allowResolutionReduce: Bool) {
        for (sim, initialQ, slots, run) in Self.allRuns(allowResolutionReduce: allowResolutionReduce)
        where !Self.reachable(sim, allowResolutionReduce: allowResolutionReduce) {
            let label = "\(sim), initialQ \(initialQ), slots \(slots)"
            #expect(run.search.best == nil, "\(label)")
            #expect(run.reason == .unreachable, "got \(String(describing: run.reason)): \(label)")
            #expect(run.search.smallest != nil, "\(label)")
        }
    }

    @Test("Drops all the way to ⅛ scale when that's the only way to fit")
    func reachesEighthScale() {
        let sim = SimulatedEncoder(ratio: 100, k: 2.9, cap: 1e6)    // fits only at ⅛
        let run = runSearch(SizeSearch(cap: sim.cap, initialQ: 0.5, sourceBytes: sim.bytes(q: 1, scale: 1),
                                       allowResolutionReduce: true, slots: 1)) { sim.bytes(q: $0, scale: $1) }
        #expect(run.search.best?.scale == 0.125)
    }

    /// The 1-byte lo seed used to make regula falsi creep down from above, one tiny
    /// step per pass, and run out of passes before reaching a target near q = 0.10.
    @Test("Finds targets that only fit near the lowest quality",
          arguments: [0.11, 0.12, 0.15], [1.3, 1.6, 2.9])
    func lowQualityTargets(qStar: Double, k: Double) {
        for step in [0.0, 0.02] { for initialQ in [0.30, 0.37, 0.5] {
            let sim = SimulatedEncoder.fitting(at: qStar, k: k, step: step)
            let run = runSearch(SizeSearch(cap: sim.cap, initialQ: initialQ, sourceBytes: sim.bytes(q: 1, scale: 1),
                                           allowResolutionReduce: false, slots: 1)) { sim.bytes(q: $0, scale: $1) }
            let label = "step \(step), initialQ \(initialQ): \(run.search.passCount) passes, \(String(describing: run.reason))"
            #expect(run.search.best != nil, "no output: \(label)")
            #expect(run.search.passCount <= 8, "\(label)")
        }}
    }

    /// Single-engine Macs pay for every pass in sequence, so the search must be quick
    /// when the target fits at full resolution.
    @Test("Single-slot searches converge quickly at full resolution")
    func singleSlotEfficiency() {
        var passes: [Int] = []
        for (sim, _, slots, run) in Self.allRuns(allowResolutionReduce: false)
        where slots == 1 && Self.reachable(sim, allowResolutionReduce: false) {
            passes.append(run.search.passCount)
            #expect(run.search.passCount <= 10, "\(run.search.passCount) passes: \(sim)")
        }
        let mean = Double(passes.reduce(0, +)) / Double(passes.count)
        #expect(mean <= 4.0, "mean \(mean) passes")
    }

    @Test("A hit is reported only for a result in the band")
    func hitMeansInBand() {
        for (sim, _, _, run) in Self.allRuns(allowResolutionReduce: true) where run.reason == .hit {
            let best = run.search.best
            #expect(best != nil && best!.bytes >= run.search.softFloor && best!.bytes <= sim.cap, "\(sim)")
        }
    }
}
