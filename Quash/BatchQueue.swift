import Darwin
import Foundation
import Combine
import VideoToolbox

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

    /// Security-scoped bookmark for the output file's parent directory.
    /// Resolved by ContentView before encoding starts; gives the encoder
    /// write access to create the output file inside a sandboxed directory.
    var outputDirectoryBookmark: Data? = nil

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
    @Published var isProcessing = false
    /// Number of hardware encoder slots available — used for parallel passes within one file.
    @Published private(set) var hwSlots = 1
    /// Always 1: files are processed sequentially; hwSlots is used for intra-file parallelism.
    let maxConcurrent = 1

    private var activeEncoders:  [UUID: VideoEncoder]  = [:]
    private var activeTasks:     [UUID: Task<Void, Never>] = [:]
    private var progressSinks:   [UUID: AnyCancellable] = [:]
    /// Active security-scoped directory URLs that must be stopped when an item finishes or is cancelled.
    private var activeDirURLs:   [UUID: URL] = [:]

    /// True when hardware HEVC encoding is available.
    private(set) var hardwareAvailable = false

    init() {
        let (hw, maxHW) = BatchQueue.detectHardwareCapacity()
        hardwareAvailable = hw
        hwSlots = maxHW
        EncoderSupport.log.info("BatchQueue: hw=\(hw) hwSlots=\(maxHW)")
    }

    // MARK: - Hardware capacity detection

    /// Returns (hardwareAvailable, independentVEECount).
    ///
    /// hwSlots maps to the number of independent Video Encode Engines on the chip.
    /// VTCompressionSession session-count probing is intentionally NOT used here: VT
    /// accepts many sessions on a single VEE by time-sharing, so the probe would
    /// over-count. Time-shared sessions each run at 1/N bandwidth; early-aborting
    /// sessions do NOT release their pre-allocated time-slice to the survivor.
    /// Result: N parallel sessions take N× longer per round, cancelling out the
    /// bracket-collapse benefit.  The correct parallel degree is the number of
    /// *physically independent* VEEs, derived from the chip marketing name.
    ///
    /// Apple Silicon VEE counts (from Apple tech specs):
    ///   Base (M1/M2/M3/M4)      → 1 VEE → hwSlots = 1
    ///   Pro  (M1–M4 Pro)        → 1 VEE → hwSlots = 1  (higher throughput, same count)
    ///   Max  (M1–M4 Max)        → 2 VEE → hwSlots = 2
    ///   Ultra (M1–M3 Ultra)     → 4 VEE → hwSlots = 4  (two Max dies via UltraFusion)
    ///
    /// Intel Macs with hardware HEVC → 1 VEE → hwSlots = 1
    private static func detectHardwareCapacity() -> (Bool, Int) {
        // Step 1: confirm hardware HEVC encode is available at all.
        var probe: VTCompressionSession?
        let probeStatus = VTCompressionSessionCreate(
            allocator: nil, width: 1920, height: 1080,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil,
            compressionSessionOut: &probe)
        if let s = probe { VTCompressionSessionInvalidate(s) }

        guard probeStatus == noErr else {
            // No hardware HEVC — software only, always single-pass RF.
            EncoderSupport.log.info("Hardware HEVC unavailable (status \(probeStatus)) — software RF, hwSlots=1")
            return (false, 1)
        }

        // Step 2: derive independent VEE count from the chip brand string.
        let veeCount = independentVEECount()
        EncoderSupport.log.info("Hardware HEVC available — chip VEE count: \(veeCount)")
        return (true, veeCount)
    }

    /// Reads `machdep.cpu.brand_string` (available on both Intel and Apple Silicon)
    /// and maps the chip tier to the number of physically independent Video Encode Engines.
    private static func independentVEECount() -> Int {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return 1 }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        let brand = String(cString: buffer)
        EncoderSupport.log.info("CPU brand: \(brand)")

        // Only Apple Silicon chips exceed 1 VEE.
        guard brand.contains("Apple") else { return 1 }

        let lower = brand.lowercased()
        if lower.contains("ultra") { return 4 }   // two Max dies fused
        if lower.contains("max")   { return 2 }   // dual media engine
        return 1                                   // base or Pro — single media engine
    }

    // MARK: - Queue management

    func addItems(urls: [URL], targetSizeMB: Double, allowResolutionReduce: Bool) {
        for url in urls {
            let outURL = BatchQueue.autoOutputURL(for: url)
            let item = QueueItem(
                inputURL: url,
                outputURL: outURL,
                targetSizeMB: targetSizeMB,
                allowResolutionReduce: allowResolutionReduce
            )
            items.append(item)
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
        isProcessing = true
        scheduleNext()
    }

    func cancelItem(id: UUID) {
        activeEncoders[id]?.cancel()
        activeEncoders.removeValue(forKey: id)
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        progressSinks.removeValue(forKey: id)
        activeDirURLs[id]?.stopAccessingSecurityScopedResource()
        activeDirURLs.removeValue(forKey: id)
    }

    func cancelAll() {
        for (id, encoder) in activeEncoders {
            encoder.cancel()
            activeTasks[id]?.cancel()
        }
        for (_, dirURL) in activeDirURLs {
            dirURL.stopAccessingSecurityScopedResource()
        }
        activeEncoders.removeAll()
        activeTasks.removeAll()
        progressSinks.removeAll()
        activeDirURLs.removeAll()
        // Mark any still-encoding items as pending so queue can be restarted
        for item in items where item.status == .encoding {
            item.status = .pending
        }
        isProcessing = false
    }

    private func scheduleNext() {
        // If cancelAll() has run, isProcessing is false and we must not start new encodes.
        // The completion task in startEncoding calls scheduleNext() after receiving the
        // encoder's .done state — but cancelAll() may have already cleared isProcessing
        // before that async delivery fires.  This guard is the single choke-point.
        guard isProcessing else { return }
        let activeCount = items.filter { $0.status == .encoding }.count
        let slotsAvailable = maxConcurrent - activeCount
        guard slotsAvailable > 0 else { return }

        let pending = items.filter { $0.status == .pending }
        let toStart = pending.prefix(slotsAvailable)

        for item in toStart {
            startEncoding(item: item)
        }

        // If nothing is active and nothing is pending, we're done
        if items.filter({ $0.status == .encoding }).isEmpty &&
           items.filter({ $0.status == .pending }).isEmpty {
            isProcessing = false
        }
    }

    private func startEncoding(item: QueueItem) {
        let encoder = VideoEncoder()
        activeEncoders[item.id] = encoder
        item.status = .encoding

        // Forward encoder progress to item
        let sink = encoder.$progress.sink { [weak item] p in
            item?.progress = p
        }
        progressSinks[item.id] = sink

        // Resolve security-scoped access for the output directory.
        // The output URL itself has no bookmark (it's a new file that doesn't exist yet),
        // so we access its parent directory instead — this covers creating files inside it.
        var resolvedDirURL: URL? = nil
        if let bookmarkData = item.outputDirectoryBookmark {
            var stale = false
            if let dirURL = try? URL(resolvingBookmarkData: bookmarkData,
                                     options: .withSecurityScope,
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &stale), !stale {
                if dirURL.startAccessingSecurityScopedResource() {
                    resolvedDirURL = dirURL
                    activeDirURLs[item.id] = dirURL
                    EncoderSupport.log.info("Output dir access granted: \(dirURL.path)")
                }
            }
        }
        if resolvedDirURL == nil {
            EncoderSupport.log.warning("No output directory bookmark for \(item.outputURL.deletingLastPathComponent().path) — write may fail")
        }

        // Input file security-scoped access
        let inAccessing = item.inputURL.startAccessingSecurityScopedResource()

        let config = EncodingConfig(
            targetFileSizeMB:      item.targetSizeMB,
            inputURL:              item.inputURL,
            outputURL:             item.outputURL,
            allowResolutionReduce: item.allowResolutionReduce
        )
        encoder.encode(config: config, hwSlots: hwSlots)

        // Watch for completion
        let itemID = item.id
        activeTasks[itemID] = Task { @MainActor [weak self, weak item] in
            for await state in encoder.$state.values {
                if case .done(let result) = state {
                    item?.result = result
                    item?.status = .done

                    // Release resources
                    if inAccessing { item?.inputURL.stopAccessingSecurityScopedResource() }
                    self?.activeDirURLs[itemID]?.stopAccessingSecurityScopedResource()

                    self?.activeEncoders.removeValue(forKey: itemID)
                    self?.activeTasks.removeValue(forKey: itemID)
                    self?.progressSinks.removeValue(forKey: itemID)
                    self?.activeDirURLs.removeValue(forKey: itemID)

                    // Schedule next item in queue
                    self?.scheduleNext()
                    break
                }
            }
        }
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

    var completedCount: Int { items.filter { $0.status == .done }.count }
    var successCount: Int {
        items.filter {
            if case .done = $0.status, case .success = $0.result { return true }
            return false
        }.count
    }
}
