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

    func bytes(q: Double, scale: Double) -> Double {
        let quantised = (q / 0.02).rounded() * 0.02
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

    /// Replays a real hardware encode from the log: first probe overshoots by 36%,
    /// regula falsi lands at +4.4%, then at −1.1% (a hit).
    @Test("Replays a logged hardware encode")
    func replayRealLog() {
        let target = 800_000.0 / 1.359
        let cap = target - 5_581
        let measured: [Double: Double] = [0.616: target * 1.359, 0.476: target * 1.044, 0.457: target * 0.989]

        let run = runSearch(SizeSearch(cap: cap, initialQ: 0.616, sourceBytes: 0,
                                       allowResolutionReduce: false, slots: 1)) { q, _ in
            // Look up the nearest logged q; the log rounds to three decimals.
            measured.min { abs($0.key - q) < abs($1.key - q) }!.value
        }

        let qs = run.rounds.flatMap { $0 }
        #expect(qs.count == 3)
        for (got, want) in zip(qs, [0.616, 0.476, 0.457]) {
            #expect(abs(got - want) < 0.0005, "probed \(got), log shows \(want)")
        }
        #expect(run.reason == .hit)
        #expect(run.search.best?.bytes == target * 0.989)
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

    @Test("A hit is reported only for a result in the band")
    func hitMeansInBand() {
        for (sim, _, _, run) in Self.allRuns(allowResolutionReduce: true) where run.reason == .hit {
            let best = run.search.best
            #expect(best != nil && best!.bytes >= run.search.softFloor && best!.bytes <= sim.cap, "\(sim)")
        }
    }
}
