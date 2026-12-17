import Darwin
import Foundation
import Combine
import CoreGraphics

// MARK: - Queue Item

@MainActor
final class QueueItem: ObservableObject, Identifiable {
    let id = UUID()
    let inputURL: URL
    var outputURL: URL
    var targetSizeMB: Double
    var allowResolutionReduce: Bool

    @Published var status: QueueItemStatus = .pending
    @Published var progress = EncodingProgress()
    @Published var result: EncodingResult? = nil
    /// Cancel requested; the encoder is wrapping up (possibly saving a partial result).
    @Published var isCancelling = false

    /// Security-scoped URL for the output file's parent directory, resolved from a
    /// bookmark by ContentView before encoding starts. Gives the encoder write
    /// access to create the output file inside a sandboxed directory.
    var outputDirectoryURL: URL? = nil

    // Asset metadata populated during probe
    var filename: String { inputURL.lastPathComponent }
    var assetDuration: Double = 0
    var assetSize: CGSize = .zero
    var assetBitrateMbps: Double = 0

    init(inputURL: URL, outputURL: URL, targetSizeMB: Double, allowResolutionReduce: Bool) {
        self.inputURL = inputURL
        self.outputURL = outputURL
        self.targetSizeMB = targetSizeMB
        self.allowResolutionReduce = allowResolutionReduce
    }
}

enum QueueItemStatus: Equatable {
    case pending
    case encoding
    case done
}

// MARK: - Batch Queue

@MainActor
final class BatchQueue: ObservableObject {

    @Published var items: [QueueItem] = []
    @Published var isProcessing = false {
        didSet { updateDockProgress() }
    }
    /// Number of hardware encoder slots — used for parallel passes within one file.
    /// Files themselves are processed one at a time.
    let hwSlots: Int
    /// True when hardware HEVC encoding is available.
    let hardwareAvailable = EncoderSupport.hardwareHEVCAvailable

    /// Everything held for the one item currently encoding; released together.
    private struct ActiveJob {
        let encoder: VideoEncoder
        var watcher: Task<Void, Never>?
        var progressSink: AnyCancellable?
        let outputDirURL: URL?          // security-scoped, started
        let inputURL: URL?              // security-scoped, started
    }
    private var activeJobs: [UUID: ActiveJob] = [:]

    /// Files finished / succeeded since the last startProcessing() — for the summary notification.
    private var runFinished  = 0
    private var runSucceeded = 0

    init() {
        hwSlots = hardwareAvailable ? BatchQueue.independentVEECount() : 1
        EncoderSupport.log.info("BatchQueue: hw=\(hardwareAvailable) hwSlots=\(hwSlots)")
    }

    // MARK: - Hardware capacity detection

    /// Number of physically independent Video Encode Engines, from the chip brand string.
    ///
    /// VTCompressionSession session-count probing is intentionally NOT used: VT accepts
    /// many sessions on a single VEE by time-sharing, so it over-counts. Time-shared
    /// sessions each run at 1/N bandwidth, cancelling out the bracket-collapse benefit.
    ///
    /// Apple Silicon: base/Pro → 1, Max → 2, Ultra → 4 (two Max dies). Intel → 1.
    private static func independentVEECount() -> Int {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return 1 }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        let brand = String(cString: buffer)
        EncoderSupport.log.info("CPU brand: \(brand)")

        guard brand.contains("Apple") else { return 1 }
        let lower = brand.lowercased()
        if lower.contains("ultra") { return 4 }
        if lower.contains("max")   { return 2 }
        return 1
    }

    // MARK: - Queue management

    func addItems(urls: [URL], targetSizeMB: Double, allowResolutionReduce: Bool) {
        items += urls.map {
            QueueItem(inputURL: $0, outputURL: BatchQueue.autoOutputURL(for: $0),
                      targetSizeMB: targetSizeMB, allowResolutionReduce: allowResolutionReduce)
        }
    }

    func removeItem(id: UUID) {
        cancelItem(id: id)
        items.removeAll { $0.id == id }
    }

    func clearCompleted() {
        items.removeAll { $0.status == .done }
    }

    /// Sync settings onto every pending item — call this just before startProcessing()
    /// so that changes made in the UI after adding files are honoured.
    func updatePendingSettings(targetSizeMB: Double, allowResolutionReduce: Bool) {
        for item in items where item.status == .pending {
            item.targetSizeMB          = targetSizeMB
            item.allowResolutionReduce = allowResolutionReduce
        }
    }

    // MARK: - Processing

    func startProcessing() {
        guard !isProcessing else { return }
        runFinished = 0; runSucceeded = 0
        isProcessing = true
        scheduleNext()
    }

    /// Asks the item's encoder to stop. The job stays alive — keeping output-directory
    /// access — until the encoder publishes its final result, so a partial result can
    /// still be saved. The completion watcher then marks the item done and releases it.
    func cancelItem(id: UUID) {
        guard let job = activeJobs[id] else { return }
        items.first { $0.id == id }?.isCancelling = true
        job.encoder.cancel()
    }

    /// Stops the queue: no further items start, and the running one is cancelled.
    /// Pending items stay pending so the queue can be restarted.
    func cancelAll() {
        isProcessing = false
        for id in Array(activeJobs.keys) { cancelItem(id: id) }
    }

    /// Stops the watcher/progress forwarding and releases security-scoped access.
    private func releaseJob(id: UUID) {
        guard let job = activeJobs.removeValue(forKey: id) else { return }
        job.watcher?.cancel()
        job.outputDirURL?.stopAccessingSecurityScopedResource()
        job.inputURL?.stopAccessingSecurityScopedResource()
    }

    /// Starts the next pending item if nothing is encoding. Every completion funnels
    /// through here; the isProcessing guard stops a late completion from restarting
    /// the queue after cancelAll().
    private func scheduleNext() {
        guard isProcessing, !items.contains(where: { $0.status == .encoding }) else { return }
        if let next = items.first(where: { $0.status == .pending }) {
            startEncoding(item: next)
        } else {
            isProcessing = false
            // Only reached when the queue drains naturally — cancelAll() clears
            // isProcessing first, so a cancelled run never posts a summary.
            // A single-file run already got its per-file notification.
            if runFinished > 1 {
                if runSucceeded == runFinished {
                    EncodeNotifications.postQueueComplete(count: runFinished)
                } else {
                    EncodeNotifications.postQueueCompleteWithFailures(success: runSucceeded, total: runFinished)
                }
            }
        }
    }

    private func notifyFinished(filename: String, result: EncodingResult) {
        switch result {
        case .success(_, let sizeMB, let duration, _):
            EncodeNotifications.postComplete(sizeMB: sizeMB, duration: duration, filename: filename)
        case .failure(let message):
            EncodeNotifications.postFailed(filename: filename, message: message)
        case .cancelledWithResult(_, let sizeMB):
            EncodeNotifications.postCancelledWithResult(sizeMB: sizeMB, filename: filename)
        case .cancelled:
            break   // user-initiated with nothing saved — nothing to tell them
        }
    }

    private func startEncoding(item: QueueItem) {
        let encoder = VideoEncoder()
        item.status = .encoding

        // The output file doesn't exist yet, so access its parent directory instead.
        var outputDirURL: URL? = nil
        if let dirURL = item.outputDirectoryURL, dirURL.startAccessingSecurityScopedResource() {
            outputDirURL = dirURL
        } else {
            EncoderSupport.log.warning("No output directory access for \(item.outputURL.deletingLastPathComponent().path) — write may fail")
        }

        let itemID   = item.id
        let filename = item.filename
        var job = ActiveJob(encoder: encoder,
                            outputDirURL: outputDirURL,
                            inputURL: item.inputURL.startAccessingSecurityScopedResource() ? item.inputURL : nil)
        job.progressSink = encoder.$progress.sink { [weak self, weak item] in
            item?.progress = $0
            self?.updateDockProgress()
        }
        job.watcher = Task { [weak self, weak item] in
            for await state in encoder.$state.values {
                guard case .done(let result) = state else { continue }
                item?.result = result
                item?.status = .done
                item?.isCancelling = false
                self?.runFinished += 1
                if case .success = result { self?.runSucceeded += 1 }
                self?.notifyFinished(filename: filename, result: result)
                self?.releaseJob(id: itemID)
                self?.scheduleNext()
                return
            }
        }
        activeJobs[itemID] = job

        encoder.encode(config: EncodingConfig(
            targetFileSizeMB:      item.targetSizeMB,
            inputURL:              item.inputURL,
            outputURL:             item.outputURL,
            allowResolutionReduce: item.allowResolutionReduce
        ), hwSlots: hwSlots)
    }

    // MARK: - Auto output URL

    static func autoOutputURL(for inputURL: URL) -> URL {
        let dir  = inputURL.deletingLastPathComponent()
        let stem = inputURL.deletingPathExtension().lastPathComponent
        let base = dir.appendingPathComponent(stem + "_quash").appendingPathExtension("mp4")

        if !FileManager.default.fileExists(atPath: base.path) { return base }

        for i in 2...999 {
            let candidate = dir.appendingPathComponent("\(stem)_quash_\(i)").appendingPathExtension("mp4")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return base
    }

    // MARK: - Aggregate progress

    /// Mirrors overall queue progress onto the Dock tile. Driven from the encoder's
    /// progress stream (per-item progress doesn't change `items`, so views can't see it).
    private func updateDockProgress() {
        if isProcessing {
            DockProgress.show(percent: overallProgress)
        } else {
            DockProgress.clear()
        }
    }

    var overallProgress: Double {
        let total = items.count
        guard total > 0 else { return 0 }
        let sum = items.reduce(0.0) { acc, item in
            switch item.status {
            case .done:     return acc + 1.0
            case .encoding: return acc + item.progress.percentComplete
            case .pending:  return acc
            }
        }
        return sum / Double(total)
    }

    var completedCount: Int { items.count { $0.status == .done } }
}
