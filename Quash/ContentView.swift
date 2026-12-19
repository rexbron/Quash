import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

// MARK: - Content View

struct ContentView: View {
    @StateObject private var queue: BatchQueue
    @EnvironmentObject private var appState: AppState

    /// `queue` is injectable so previews (and the README screenshots) can show a populated queue.
    init() {
        _queue = StateObject(wrappedValue: BatchQueue())
    }

    init(queue: BatchQueue) {
        _queue = StateObject(wrappedValue: queue)
    }

    @State private var targetSizeMB:        Double = 100
    @State private var targetSizeText:      String = "100"
    @State private var isDraggingOver:      Bool   = false
    @State private var showFilePicker:      Bool   = false
    @State private var allowResolutionReduce: Bool = true

    // MARK: Body

    var body: some View {
        ZStack {
            backgroundView
            VStack(spacing: 0) {
                titleBar.padding(.top, 28)
                ScrollView {
                    VStack(spacing: 20) {
                        dropZone
                        settingsCard
                        if !queue.items.isEmpty {
                            queueCard
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.bottom, 32)
                }
            }
        }
        .frame(width: 640)
        .onReceive(appState.$pendingURLs) { urls in
            guard !urls.isEmpty else { return }
            addURLs(urls)
            appState.pendingURLs = []
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: videoContentTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { addURLs(urls) }
        }
    }

    // MARK: Background

    var backgroundView: some View {
        ZStack {
            Color(red: 0.07, green: 0.07, blue: 0.10)
            Canvas { ctx, size in
                let spacing: CGFloat = 40
                var path = Path()
                var x: CGFloat = 0
                while x <= size.width {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    x += spacing
                }
                var y: CGFloat = 0
                while y <= size.height {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    y += spacing
                }
                ctx.stroke(path, with: .color(.white.opacity(0.03)), lineWidth: 0.5)
            }
            RadialGradient(colors: [Color(red: 0.2, green: 0.5, blue: 1.0).opacity(0.12), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 500)
            RadialGradient(colors: [Color(red: 0.8, green: 0.2, blue: 1.0).opacity(0.08), .clear],
                           center: .bottomTrailing, startRadius: 0, endRadius: 500)
        }
        .ignoresSafeArea()
    }

    // MARK: Title bar

    var titleBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.compress.vertical")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(LinearGradient(colors: [.blue, .purple],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing))
                Text("Quash")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(queue.hardwareAvailable ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                    .shadow(color: queue.hardwareAvailable ? .green : .orange, radius: 3)
                Text(!queue.hardwareAvailable ? "Software Encoding Mode"
                     : queue.hwSlots > 1 ? "Hardware Acceleration · \(queue.hwSlots) parallel passes"
                     : "Hardware Acceleration")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.5))
            }
        }
        .padding(.bottom, 24)
    }

    // MARK: Drop zone

    var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(isDraggingOver ? Color.blue.opacity(0.12) : Color.white.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(
                            isDraggingOver ? Color.blue.opacity(0.8) : Color.white.opacity(0.10),
                            style: StrokeStyle(lineWidth: 1.5, dash: isDraggingOver ? [] : [6, 4])
                        )
                )

            VStack(spacing: 14) {
                ZStack {
                    Circle().fill(Color.blue.opacity(0.12)).frame(width: 60, height: 60)
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(Color.white.opacity(0.4))
                }
                .scaleEffect(isDraggingOver ? 1.1 : 1.0)
                .animation(.spring(response: 0.3), value: isDraggingOver)

                VStack(spacing: 4) {
                    Text("Drop video files here")
                        .font(.system(size: 14, weight: .medium)).foregroundColor(.white.opacity(0.7))
                    Text("Multiple files supported · or click to browse")
                        .font(.system(size: 12)).foregroundColor(.white.opacity(0.35))
                }

                Button("Browse Files") { showFilePicker = true }
                    .buttonStyle(GhostButtonStyle())
            }
            .padding(.vertical, 32).padding(.horizontal, 24)
        }
        .dropDestination(for: URL.self) { urls, _ in
            addURLs(urls)
            return !urls.isEmpty
        } isTargeted: { isDraggingOver = $0 }
        .animation(.easeInOut(duration: 0.2), value: isDraggingOver)
    }

    // MARK: Settings card

    var settingsCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("SETTINGS")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.3))
                .tracking(2)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Target File Size")
                        .font(.system(size: 13, weight: .medium)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    HStack(spacing: 4) {
                        TextField("", text: $targetSizeText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 56)
                            .onChange(of: targetSizeText) { _, v in
                                if let d = Double(v), d > 0 { targetSizeMB = d }
                            }
                        Text("MB").font(.system(size: 12)).foregroundColor(.white.opacity(0.4))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 8) {
                    ForEach([25.0, 50.0, 100.0, 250.0, 500.0], id: \.self) { size in
                        Button {
                            targetSizeMB   = size
                            targetSizeText = String(Int(size))
                        } label: {
                            Text("\(Int(size)) MB")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(targetSizeMB == size ? .black : .white.opacity(0.6))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(targetSizeMB == size ? Color.white : Color.white.opacity(0.07))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }

            Divider().background(Color.white.opacity(0.08))

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Reduce Resolution if Needed")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                    Text("Halves output dimensions when target is very tight.")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.4))
                }
                Spacer()
                Toggle("", isOn: $allowResolutionReduce)
                    .toggleStyle(.switch).tint(.blue).labelsHidden()
            }
        }
        .padding(20)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
    }

    // MARK: Queue card

    var queueCard: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("QUEUE")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.3))
                    .tracking(2)
                Spacer()
                if queue.isProcessing {
                    Text("\(queue.completedCount)/\(queue.items.count) done")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.4))
                }
                if queue.items.contains(where: { $0.status == .done }) {
                    Button("Clear Done") { queue.clearCompleted() }
                        .buttonStyle(GhostButtonStyle())
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 12)

            // Item rows
            VStack(spacing: 1) {
                ForEach(queue.items) { item in
                    QueueItemRow(item: item, onRemove: { queue.removeItem(id: item.id) })
                }
            }

            Divider().background(Color.white.opacity(0.08)).padding(.horizontal, 20)

            // Start / Cancel All controls
            HStack(spacing: 12) {
                if queue.isProcessing {
                    Button("Cancel All") { queue.cancelAll() }
                        .buttonStyle(GhostButtonStyle(destructive: true))
                } else {
                    let pendingCount = queue.items.count { $0.status == .pending }
                    Button {
                        queue.updatePendingSettings(targetSizeMB: targetSizeMB,
                                                    allowResolutionReduce: allowResolutionReduce)
                        guard acquireOutputDirectoryAccess(
                            for: queue.items.filter { $0.status == .pending }) else { return }
                        queue.startProcessing()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.fill")
                            Text(pendingCount == 1
                                 ? "Quash 1 file to \(targetSizeText) MB"
                                 : "Quash \(pendingCount) files to \(targetSizeText) MB")
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(
                            LinearGradient(colors: [Color(red: 0.2, green: 0.4, blue: 1.0),
                                                    Color(red: 0.5, green: 0.1, blue: 0.9)],
                                           startPoint: .leading, endPoint: .trailing)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .shadow(color: .blue.opacity(0.3), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .disabled(pendingCount == 0)
                    .opacity(pendingCount == 0 ? 0.5 : 1)
                }
            }
            .padding(20)
        }
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
    }

    // MARK: Actions

    func addURLs(_ urls: [URL]) {
        queue.addItems(
            urls: urls,
            targetSizeMB: targetSizeMB,
            allowResolutionReduce: allowResolutionReduce
        )
    }

    /// Ensures every pending item has a security-scoped bookmark for its output directory.
    ///
    /// The sandbox blocks creating new files at arbitrary paths even with the
    /// `com.apple.security.files.user-selected.read-write` entitlement — that grant
    /// covers only the specific files the user selected, not their parent directories.
    /// A security-scoped directory bookmark (obtained via NSOpenPanel) extends write
    /// access to the whole folder, letting the encoder create the output file.
    ///
    /// Bookmarks are cached in UserDefaults keyed by directory path, so the panel
    /// only appears once per unique directory across app launches.
    ///
    /// Returns false if the user cancels any panel (caller should not start encoding).
    func acquireOutputDirectoryAccess(for pendingItems: [QueueItem]) -> Bool {
        guard !pendingItems.isEmpty else { return true }

        // Group items by their output directory path
        let grouped = Dictionary(
            grouping: pendingItems,
            by: { $0.outputURL.deletingLastPathComponent().standardized.path }
        )

        // Load persisted bookmarks
        var stored = (UserDefaults.standard.dictionary(forKey: "outputDirBookmarks")
                      as? [String: Data]) ?? [:]

        for (dirPath, itemsInDir) in grouped {
            // Try the cached bookmark first
            if let data = stored[dirPath] {
                var stale = false
                if let dirURL = try? URL(resolvingBookmarkData: data,
                                         options: .withSecurityScope,
                                         relativeTo: nil,
                                         bookmarkDataIsStale: &stale), !stale {
                    for item in itemsInDir { item.outputDirectoryURL = dirURL }
                    continue
                }
                // Stale — drop and re-request
                stored.removeValue(forKey: dirPath)
            }

            // Ask the user to grant write access to this directory.
            // The panel opens pre-navigated to the correct folder; the user just
            // clicks "Grant Access" without needing to navigate anywhere.
            let panel = NSOpenPanel()
            panel.message  = "Quash needs permission to save compressed files in \"\(URL(fileURLWithPath: dirPath).lastPathComponent)\"."
            panel.prompt   = "Grant Access"
            panel.canChooseFiles          = false
            panel.canChooseDirectories    = true
            panel.canCreateDirectories    = false
            panel.allowsMultipleSelection = false
            panel.directoryURL = URL(fileURLWithPath: dirPath)

            guard panel.runModal() == .OK, let grantedURL = panel.url else {
                return false  // user cancelled — do not start encoding
            }

            // Create a persistent security-scoped bookmark for the granted directory
            guard let bookmarkData = try? grantedURL.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) else {
                EncoderSupport.log.warning("acquireOutputDir: could not create bookmark for \(dirPath)")
                continue
            }

            stored[grantedURL.standardized.path] = bookmarkData
            for item in itemsInDir { item.outputDirectoryURL = grantedURL }
        }

        UserDefaults.standard.set(stored, forKey: "outputDirBookmarks")
        return true
    }

    // MARK: Helpers

    var videoContentTypes: [UTType] {
        [.movie, .video, .mpeg4Movie, .quickTimeMovie,
         UTType("public.avi") ?? .movie,
         UTType("com.microsoft.windows-media-wmv") ?? .movie]
    }
}

// MARK: - Queue Item Row

struct QueueItemRow: View {
    @ObservedObject var item: QueueItem
    let onRemove: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                // Status icon
                statusIcon
                    .frame(width: 20)

                // File name + output path
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.filename)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                        .lineLimit(1).truncationMode(.middle)
                    Text(item.outputURL.lastPathComponent)
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.35))
                        .lineLimit(1).truncationMode(.middle)
                }

                Spacer()

                // Right-side status / result
                rightSide
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            // Progress bar (encoding only)
            if item.status == .encoding {
                encodeProgressBar
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
            }
        }
        .background(Color.white.opacity(0.02))
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch item.status {
        case .pending:
            Image(systemName: "clock")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.3))
        case .encoding:
            ProgressView()
                .scaleEffect(0.6)
                .tint(.blue)
        case .done:
            if let result = item.result {
                switch result {
                case .success:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(LinearGradient(colors: [.green, .cyan],
                                                        startPoint: .top, endPoint: .bottom))
                case .failure:
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14)).foregroundColor(.red)
                case .cancelled:
                    Image(systemName: "stop.circle")
                        .font(.system(size: 14)).foregroundColor(.orange)
                case .cancelledWithResult:
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 14)).foregroundColor(.orange)
                }
            }
        }
    }

    @ViewBuilder
    private var rightSide: some View {
        switch item.status {
        case .pending:
            Button { onRemove() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.3))
                    .padding(6)
                    .background(Color.white.opacity(0.06))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

        case .encoding:
            VStack(alignment: .trailing, spacing: 2) {
                if item.isCancelling {
                    Text("Cancelling…")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.orange)
                } else if item.progress.isCopying {
                    Text("Saving…")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.cyan)
                } else {
                    Text(String(format: "%.0f%%", item.progress.percentComplete * 100))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    if item.progress.estimatedSecondsRemaining != nil {
                        Text(item.progress.formattedRemaining + " left")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.35))
                    }
                }
            }

        case .done:
            if let result = item.result {
                switch result {
                case .success(let url, let sizeMB, _, _):
                    savedFile(url, sizeMB: sizeMB, color: .green)
                case .cancelledWithResult(let url, let sizeMB):
                    savedFile(url, sizeMB: sizeMB, color: .orange)
                case .failure(let msg):
                    Text(msg)
                        .font(.system(size: 10))
                        .foregroundColor(.red.opacity(0.7))
                        .lineLimit(2)
                        .frame(maxWidth: 160, alignment: .trailing)
                case .cancelled:
                    Text("Cancelled")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.3))
                }
            }
        }
    }

    private func savedFile(_ url: URL, sizeMB: Double, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(String(format: "%.1f MB", sizeMB))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(color.opacity(0.9))
            Button("Show") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .buttonStyle(GhostButtonStyle())
        }
    }

    private var encodeProgressBar: some View {
        let pct = item.progress.isCopying ? item.progress.copyProgress : item.progress.percentComplete
        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.08)).frame(height: 4)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(item.progress.isCopying
                              ? LinearGradient(colors: [.green, .cyan], startPoint: .leading, endPoint: .trailing)
                              : LinearGradient(colors: [.blue, .purple], startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * pct, height: 4)
                        .animation(.easeInOut(duration: 0.3), value: pct)
                }
            }
            .frame(height: 4)

            if !item.progress.isCopying {
                HStack(spacing: 16) {
                    Text("Pass \(item.progress.passNumber)")
                        .font(.system(size: 10)).foregroundColor(.white.opacity(0.3))
                    if item.progress.encodeWidth > 0 {
                        Text("\(item.progress.encodeWidth)×\(item.progress.encodeHeight)")
                            .font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.3))
                        Text("q \(String(format: "%.3f", item.progress.currentQ))")
                            .font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.3))
                    }
                    if item.progress.currentFPS > 0 {
                        Text(String(format: "%.0f fps", item.progress.currentFPS))
                            .font(.system(size: 10, design: .monospaced)).foregroundColor(.blue.opacity(0.7))
                    }
                    Spacer()
                    Text(item.progress.formattedElapsed)
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.3))
                }
            }
        }
    }
}

// MARK: - Sub-components

struct GhostButtonStyle: ButtonStyle {
    var destructive: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(destructive ? .red.opacity(0.8) : .white.opacity(0.55))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(configuration.isPressed ? Color.white.opacity(0.1) : Color.white.opacity(0.06))
            )
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
    }
}

// MARK: - Previews
//
// Also the source of the README screenshots in docs/screenshots/.

#if DEBUG
@MainActor
private enum PreviewQueue {
    static func populated() -> BatchQueue {
        let queue = BatchQueue()
        func item(_ name: String, target: Double = 25) -> QueueItem {
            let url = URL(fileURLWithPath: "/Users/Shared/Movies/\(name)")
            return QueueItem(inputURL: url, outputURL: BatchQueue.autoOutputURL(for: url),
                             targetSizeMB: target, allowResolutionReduce: true)
        }

        let done = item("Birthday.mov")
        done.status = .done
        done.result = .success(outputURL: done.outputURL, finalSizeMB: 23.8, duration: 95, resolutionScale: 1)

        let encoding = item("Beach trip.mov")
        encoding.status = .encoding
        encoding.progress = EncodingProgress(framesEncoded: 620, totalFrames: 1000, elapsedSeconds: 72,
                                             estimatedSecondsRemaining: 41, isHardwareAccelerated: true,
                                             passNumber: 2, currentFPS: 58, currentQ: 0.47,
                                             encodeWidth: 3840, encodeHeight: 2160)

        queue.items = [done, encoding, item("Talk recording.mp4"), item("Screen capture.mov")]
        queue.isProcessing = true
        return queue
    }
}

/// Parks initial keyboard focus on an invisible view, so the target-size field
/// isn't shown with its text selected.
private struct ScreenshotHost<Content: View>: View {
    @FocusState private var parked: Bool
    @ViewBuilder let content: Content

    var body: some View {
        content
            .overlay(alignment: .topLeading) {
                Color.clear.frame(width: 1, height: 1).focusable().focused($parked)
            }
            .defaultFocus($parked, true)
            .preferredColorScheme(.dark)
    }
}

#Preview("Quash") {
    ScreenshotHost {
        ContentView(queue: PreviewQueue.populated())
            .environmentObject(AppState())
    }
    .frame(height: 1010)
}

#Preview("Quash") {
    ScreenshotHost {
        ContentView()
            .environmentObject(AppState())
    }
    .frame(height: 600)
}
#endif
