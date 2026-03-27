import SwiftUI
import Combine
import AVFoundation
import UniformTypeIdentifiers
import os.log

// MARK: - Content View

struct ContentView: View {
    @StateObject private var encoder = VideoEncoder()
    @EnvironmentObject private var appState: AppState

    @State private var inputURL:            URL? = nil
    @State private var targetSizeMB:        Double = 100
    @State private var targetSizeText:      String = "100"
    @State private var isDraggingOver:      Bool = false
    @State private var assetInfo:           AssetInfo? = nil
    @State private var isProbing:           Bool = false
    @State private var outputURL:           URL? = nil
    @State private var showFilePicker:      Bool = false
    @State private var allowResolutionReduce: Bool = true
    @State private var probeTask:           Task<Void, Never>? = nil
    @State private var probeError:          String? = nil

    struct AssetInfo {
        var duration:             Double
        var naturalSize:          CGSize
        var estimatedBitrateMbps: Double
        var filename:             String
    }

    // MARK: Body

    var body: some View {
        ZStack {
            backgroundView
            VStack(spacing: 0) {
                titleBar.padding(.top, 28)
                ScrollView {
                    VStack(spacing: 24) {
                        dropZone
                        if assetInfo != nil || isProbing || probeError != nil { assetInfoCard }
                        if assetInfo != nil {
                            settingsCard
                            encodeButton
                        }
                        if case .encoding = encoder.state { progressCard }
                        if case .done(let result) = encoder.state { resultCard(result: result) }
                    }
                    .padding(.horizontal, 32)
                    .padding(.bottom, 32)
                }
            }
        }
        .frame(width: 640)
        .onReceive(encoder.$progress) { p in
            if case .encoding = encoder.state {
                DockProgress.show(percent: p.percentComplete)
            }
        }
        .onReceive(appState.$pendingURLs) { urls in
            // Called when Quash is opened via the Finder Quick Action.
            // Load the first file automatically; ignore if already encoding.
            guard let url = urls.first,
                  case .idle = encoder.state else { return }
            handleDroppedURL(url)
            appState.pendingURLs = []
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: videoContentTypes,
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                handleDroppedURL(url)
            }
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
                    .fill(encoder.hardwareAvailable ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                    .shadow(color: encoder.hardwareAvailable ? .green : .orange, radius: 3)
                Text(encoder.hardwareAvailable ? "Hardware Acceleration Active" : "Software Encoding Mode")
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
                    Image(systemName: inputURL == nil ? "arrow.down.doc" : "checkmark.circle.fill")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(
                            inputURL == nil
                                ? AnyShapeStyle(Color.white.opacity(0.4))
                                : AnyShapeStyle(LinearGradient(colors: [.blue, .cyan],
                                                               startPoint: .top, endPoint: .bottom))
                        )
                }
                .scaleEffect(isDraggingOver ? 1.1 : 1.0)
                .animation(.spring(response: 0.3), value: isDraggingOver)

                if let info = assetInfo {
                    VStack(spacing: 4) {
                        Text(info.filename)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(1).truncationMode(.middle)
                        Text("\(formatDuration(info.duration))  ·  \(Int(info.naturalSize.width))×\(Int(info.naturalSize.height))  ·  \(String(format: "%.1f", info.estimatedBitrateMbps)) Mbps")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.45))
                    }
                } else if isProbing {
                    Text("Analysing video…").font(.system(size: 13)).foregroundColor(.white.opacity(0.5))
                } else {
                    VStack(spacing: 4) {
                        Text("Drop a video file here")
                            .font(.system(size: 14, weight: .medium)).foregroundColor(.white.opacity(0.7))
                        Text("or click to browse")
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.35))
                    }
                }

                Button(inputURL == nil ? "Browse Files" : "Change File") { showFilePicker = true }
                    .buttonStyle(GhostButtonStyle())
            }
            .padding(.vertical, 36).padding(.horizontal, 24)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDraggingOver) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { handleDroppedURL(url) } }
            }
            return true
        }
        .animation(.easeInOut(duration: 0.2), value: isDraggingOver)
    }

    // MARK: Asset info card

    var assetInfoCard: some View {
        Group {
            if isProbing {
                HStack(spacing: 12) {
                    ProgressView().scaleEffect(0.7).tint(.white.opacity(0.5))
                    Text("Reading file metadata…").font(.system(size: 12)).foregroundColor(.white.opacity(0.4))
                    Spacer()
                }
                .padding(16)
                .background(Color.white.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else if let msg = probeError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange.opacity(0.8))
                        .font(.system(size: 14))
                    Text(msg)
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(16)
                .background(Color.orange.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.25), lineWidth: 1))
            }
        }
    }

    // MARK: Settings card

    var settingsCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("SETTINGS")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.3))
                .tracking(2)

            // Target size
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

                // Live bitrate estimate
                if let info = assetInfo, targetSizeMB > 0 {
                    let kbps = (targetSizeMB * 8 * 1_000_000) / info.duration / 1000
                    HStack(spacing: 6) {
                        Image(systemName: "waveform").font(.system(size: 10))
                        Text("Estimated video bitrate: \(String(format: "%.0f", kbps)) kbps")
                            .font(.system(size: 11))
                        Spacer()
                        if kbps < 500 {
                            Label("Quality may be low", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 10, weight: .medium)).foregroundColor(.orange)
                        }
                    }
                    .foregroundColor(.white.opacity(0.4))
                }
            }

            Divider().background(Color.white.opacity(0.08))

            // Resolution reduction toggle
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Reduce Resolution if Needed")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                    Text("If the target is very tight, pass 2 will halve the output dimensions.")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.4))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("", isOn: $allowResolutionReduce)
                    .toggleStyle(.switch)
                    .tint(.blue)
                    .labelsHidden()
            }
        }
        .padding(20)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
    }

    // MARK: Encode button

    var encodeButton: some View {
        let isEncoding: Bool = {
            if case .encoding = encoder.state { return true }
            return false
        }()
        return Button { startEncoding() } label: {
            HStack(spacing: 10) {
                if isEncoding {
                    ProgressView().scaleEffect(0.7).tint(.white)
                    Text("Encoding…")
                } else {
                    Image(systemName: "bolt.fill")
                    Text("Quash to \(targetSizeText) MB")
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(
                LinearGradient(colors: [Color(red: 0.2, green: 0.4, blue: 1.0),
                                        Color(red: 0.5, green: 0.1, blue: 0.9)],
                               startPoint: .leading, endPoint: .trailing)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .blue.opacity(0.3), radius: 12, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(isEncoding)
    }

    // MARK: Progress card

    var progressCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                let passLabel = encoder.progress.isCopying
                    ? "COPYING"
                    : "PASS \(encoder.progress.passNumber)"
                Text(passLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.3)).tracking(2)
                Spacer()
                if encoder.hardwareAvailable {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu").font(.system(size: 9))
                        Text("GPU").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(.cyan)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.cyan.opacity(0.12)).clipShape(Capsule())
                }
            }

            // Progress bar — blue/purple for encode, green/cyan for copy
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)).frame(height: 6)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(encoder.progress.isCopying
                              ? LinearGradient(colors: [.green, .cyan], startPoint: .leading, endPoint: .trailing)
                              : LinearGradient(colors: [.blue, .purple], startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * (encoder.progress.isCopying
                                                         ? encoder.progress.copyProgress
                                                         : encoder.progress.percentComplete), height: 6)
                        .animation(.easeInOut(duration: 0.3), value: encoder.progress.isCopying
                                                                       ? encoder.progress.copyProgress
                                                                       : encoder.progress.percentComplete)
                }
            }
            .frame(height: 6)

            if encoder.progress.isCopying {
                // Copy phase: show simple status text
                Text("Saving to destination…")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.4))
            } else {
                // Encode phase: encoding params + timing stats
                if encoder.progress.encodeWidth > 0 {
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("QUALITY").font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.white.opacity(0.3)).tracking(1)
                            Text(String(format: "%.3f", encoder.progress.currentQ))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.7))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("RESOLUTION").font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.white.opacity(0.3)).tracking(1)
                            Text("\(encoder.progress.encodeWidth)×\(encoder.progress.encodeHeight)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.7))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("AUDIO").font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.white.opacity(0.3)).tracking(1)
                            Text("\(encoder.progress.audioBitrate) kbps")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.7))
                        }
                        Spacer()
                    }
                }

                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: "%.1f%%", encoder.progress.percentComplete * 100))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                        if encoder.progress.currentFPS > 0 {
                            HStack(spacing: 4) {
                                Image(systemName: "film").font(.system(size: 9))
                                Text(String(format: "%.1f fps", encoder.progress.currentFPS))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                            }
                            .foregroundColor(.blue.opacity(0.8))
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 0) {
                            Text("Elapsed: ")
                                .font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                            Text(encoder.progress.formattedElapsed)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.white.opacity(0.4))
                                .frame(minWidth: 44, alignment: .trailing)
                        }
                        HStack(spacing: 0) {
                            Text("Remaining: ")
                                .font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                            Text(encoder.progress.estimatedSecondsRemaining != nil
                                 ? encoder.progress.formattedRemaining : "—")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.white.opacity(0.4))
                                .frame(minWidth: 44, alignment: .trailing)
                        }
                    }
                }

                Button("Cancel") { encoder.cancel() }.buttonStyle(GhostButtonStyle(destructive: true))
            }
        }
        .padding(20)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
    }

    // MARK: Result card

    @ViewBuilder
    func resultCard(result: EncodingResult) -> some View {
        switch result {
        case .success(let url, let sizeMB, let duration, let resolutionScale):
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 20))
                        .foregroundStyle(LinearGradient(colors: [.green, .cyan],
                                                        startPoint: .top, endPoint: .bottom))
                    Text("Quashed").font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                    Spacer()
                }

                HStack(spacing: 24) {
                    StatBadge(label: "Final Size",  value: String(format: "%.1f MB", sizeMB))
                    StatBadge(label: "Time Taken",  value: formatDuration(duration))
                    StatBadge(label: "Codec",       value: "HEVC / H.265")
                }

                if resolutionScale < 1.0 {
                    Label(String(format: "Resolution reduced to %.0f%% to meet target.",
                                 resolutionScale * 100),
                          systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.orange)
                        .padding(10)
                        .background(Color.orange.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.orange.opacity(0.2), lineWidth: 1))
                }

                HStack(spacing: 10) {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
                    }.buttonStyle(GhostButtonStyle())
                    Button("Quash Another") { resetState() }.buttonStyle(GhostButtonStyle())
                }
            }
            .padding(20)
            .background(Color.green.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.green.opacity(0.2), lineWidth: 1))

        case .failure(let message):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundColor(.red)
                    Text("Encoding Failed").font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                }
                Text(message).font(.system(size: 12)).foregroundColor(.white.opacity(0.5))
                Button("Try Again") { resetState() }.buttonStyle(GhostButtonStyle())
            }
            .padding(20)
            .background(Color.red.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.red.opacity(0.2), lineWidth: 1))

        case .cancelled:
            HStack(spacing: 12) {
                Image(systemName: "stop.circle").foregroundColor(.orange)
                Text("Cancelled").font(.system(size: 13)).foregroundColor(.white.opacity(0.5))
                Spacer()
                Button("Start Over") { resetState() }.buttonStyle(GhostButtonStyle())
            }
            .padding(16)
            .background(Color.white.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 12))

        case .cancelledWithResult(let url, let sizeMB):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle").font(.system(size: 20)).foregroundColor(.orange)
                    Text("Cancelled — Best Result Saved")
                        .font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                    Spacer()
                }
                Text(String(format: "Encode was cancelled. Best undershoot (%.1f MB) was saved to the destination.", sizeMB))
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
                    }.buttonStyle(GhostButtonStyle())
                    Button("Start Over") { resetState() }.buttonStyle(GhostButtonStyle())
                }
            }
            .padding(20)
            .background(Color.orange.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.orange.opacity(0.2), lineWidth: 1))
        }
    }

    // MARK: Actions

    func handleDroppedURL(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        inputURL   = url
        assetInfo  = nil
        probeError = nil
        isProbing  = true
        probeTask?.cancel()
        probeTask = Task { @MainActor in
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let (duration, size, _, bitrate) = try await encoder.probeAsset(url)
                assetInfo = AssetInfo(
                    duration:             duration,
                    naturalSize:          size,
                    estimatedBitrateMbps: Double(bitrate) / 1_000_000,
                    filename:             url.lastPathComponent
                )
            } catch {
                assetInfo  = nil
                let ext    = url.pathExtension.uppercased()
                probeError = ext.isEmpty
                    ? "This file couldn't be read. Make sure it contains a video track."
                    : "\(ext) files may not be supported. Try converting to MOV or MP4 first."
                EncoderSupport.log.error("Probe failed for \(url.lastPathComponent): \(error.localizedDescription)")
            }
            isProbing = false
        }
    }

    func startEncoding() {
        guard let inURL = inputURL else { return }

        let panel = NSSavePanel()
        panel.title               = "Save quashed video"
        panel.nameFieldStringValue = inURL.deletingPathExtension().lastPathComponent + "_quash.mp4"
        panel.allowedContentTypes  = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.directoryURL         = inURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let out = panel.url else { return }
        outputURL = out

        // Start security-scoped access for both URLs and hold it for the
        // entire encode — encode() is now synchronous (fires Task.detached
        // internally) so we must not stop access until encoding is done.
        // We observe encoder.state and stop access when it reaches .done.
        let inAccessing  = inURL.startAccessingSecurityScopedResource()
        let outAccessing = out.startAccessingSecurityScopedResource()

        let config = EncodingConfig(
            targetFileSizeMB:      targetSizeMB,
            inputURL:              inURL,
            outputURL:             out,
            allowResolutionReduce: allowResolutionReduce
        )
        encoder.encode(config: config)

        // Watch for encode completion: release scopes, clear dock, post notification
        let capturedIn  = inURL
        let capturedOut = out
        let filename    = inURL.lastPathComponent
        Task { @MainActor in
            for await state in encoder.$state.values {
                if case .done(let result) = state {
                    if inAccessing  { capturedIn.stopAccessingSecurityScopedResource() }
                    if outAccessing { capturedOut.stopAccessingSecurityScopedResource() }
                    DockProgress.clear()
                    switch result {
                    case .success(_, let sizeMB, let duration, _):
                        EncodeNotifications.postComplete(sizeMB: sizeMB, duration: duration, filename: filename)
                    case .failure(let message):
                        EncodeNotifications.postFailed(filename: filename, message: message)
                    case .cancelledWithResult(_, let sizeMB):
                        EncodeNotifications.postCancelledWithResult(sizeMB: sizeMB, filename: filename)
                    case .cancelled:
                        break
                    }
                    break
                }
            }
        }
    }

    func resetState() {
        encoder.state         = .idle
        inputURL              = nil
        assetInfo             = nil
        probeError            = nil
        outputURL             = nil
        targetSizeMB          = 100
        targetSizeText        = "100"
        allowResolutionReduce = true
    }

    // MARK: Helpers

    var videoContentTypes: [UTType] {
        [.movie, .video, .mpeg4Movie, .quickTimeMovie,
         UTType("public.avi") ?? .movie,
         UTType("com.microsoft.windows-media-wmv") ?? .movie]
    }

    func formatDuration(_ s: Double) -> String {
        let t = Int(s)
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                     : String(format: "%d:%02d", m, sec)
    }
}

// MARK: - Sub-components

struct StatBadge: View {
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10)).foregroundColor(.white.opacity(0.35))
            Text(value).font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.9))
        }
    }
}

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
