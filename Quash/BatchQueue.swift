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

    private var activeEncoders: [UUID: VideoEncoder] = [:]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var progressSinks: [UUID: AnyCancellable] = [:]

    /// True when hardware HEVC encoding is available.
    private(set) var hardwareAvailable = false

    init() {
        let (hw, maxHW) = BatchQueue.detectHardwareCapacity()
        hardwareAvailable = hw
        hwSlots = maxHW
        EncoderSupport.log.info("BatchQueue: hw=\(hw) hwSlots=\(maxHW)")
    }

    // MARK: - Hardware capacity detection

    /// Probes how many simultaneous hardware HEVC encode sessions the GPU supports.
    /// Returns (hardwareAvailable, maxConcurrentEncodes).
    private static func detectHardwareCapacity() -> (Bool, Int) {
        var sessions: [VTCompressionSession] = []
        defer { sessions.forEach { VTCompressionSessionInvalidate($0) } }

        for _ in 1...8 {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: 1920, height: 1080,
                codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: [
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
                ] as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil,
                compressionSessionOut: &session)

            if status == noErr, let s = session {
                sessions.append(s)
            } else {
                break
            }
        }

        let hwCount = sessions.count
        if hwCount > 0 {
            return (true, hwCount)
        }
        // No hardware — software only; allow parallelism based on CPU cores
        let swCount = max(1, ProcessInfo.processInfo.activeProcessorCount / 4)
        return (false, swCount)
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
    }

    func cancelAll() {
        for (id, encoder) in activeEncoders {
            encoder.cancel()
            activeTasks[id]?.cancel()
        }
        activeEncoders.removeAll()
        activeTasks.removeAll()
        progressSinks.removeAll()
        // Mark any still-encoding items as pending so queue can be restarted
        for item in items where item.status == .encoding {
            item.status = .pending
        }
        isProcessing = false
    }

    private func scheduleNext() {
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

        // Start security-scoped access
        let inAccessing = item.inputURL.startAccessingSecurityScopedResource()
        let outAccessing = item.outputURL.startAccessingSecurityScopedResource()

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
                    if inAccessing  { item?.inputURL.stopAccessingSecurityScopedResource() }
                    if outAccessing { item?.outputURL.stopAccessingSecurityScopedResource() }

                    self?.activeEncoders.removeValue(forKey: itemID)
                    self?.activeTasks.removeValue(forKey: itemID)
                    self?.progressSinks.removeValue(forKey: itemID)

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
