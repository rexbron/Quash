import SwiftUI

// MARK: - Log Window View

struct LogView: View {

    @StateObject private var store = LogStore.shared
    @State private var filterLevel: LogEntry.Level? = nil
    @State private var searchText = ""
    @State private var autoScroll = true
    @State private var copyFlash  = false

    private static let clipboardTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var filtered: [LogEntry] {
        store.entries.filter { entry in
            let levelOK = filterLevel == nil || entry.level == filterLevel
            let textOK  = searchText.isEmpty
                || entry.message.localizedCaseInsensitiveContains(searchText)
            return levelOK && textOK
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            logList
        }
        .frame(minWidth: 600, minHeight: 300)
        .background(Color(NSColor.textBackgroundColor))
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            // Level filter pills
            HStack(spacing: 4) {
                levelPill(nil,           label: "All")
                levelPill(.debug,        label: "Debug")
                levelPill(.info,         label: "Info")
                levelPill(.warning,      label: "Warn")
                levelPill(.error,        label: "Error")
            }

            Divider().frame(height: 16)

            // Search
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary).font(.system(size: 11))
                TextField("Filter…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .frame(width: 160)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary).font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()

            // Auto-scroll toggle
            Toggle(isOn: $autoScroll) {
                Text("Auto-scroll")
                    .font(.system(size: 11))
            }
            .toggleStyle(.checkbox)

            // Copy to clipboard
            Button {
                let text = filtered.map { entry in
                    let ts = Self.clipboardTimeFormatter.string(from: entry.date)
                    return "\(ts) [\(entry.level.rawValue)] \(entry.message)"
                }.joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copyFlash = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copyFlash = false }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: copyFlash ? "checkmark" : "doc.on.doc")
                    Text(copyFlash ? "Copied" : "Copy")
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundColor(copyFlash ? .green : .secondary)

            // Clear
            Button("Clear") { LogStore.shared.clear() }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor))
    }

    @ViewBuilder
    private func levelPill(_ level: LogEntry.Level?, label: String) -> some View {
        let active = filterLevel == level
        Button {
            filterLevel = level
        } label: {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(active ? levelColor(level).opacity(0.2) : Color.clear)
                .foregroundColor(active ? levelColor(level) : .secondary)
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(
                    active ? levelColor(level).opacity(0.5) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: Log list

    private var logList: some View {
        ScrollViewReader { proxy in
            List(filtered) { entry in
                LogRowView(entry: entry)
                    .listRowInsets(.init(top: 1, leading: 8, bottom: 1, trailing: 8))
                    .listRowSeparator(.hidden)
                    .id(entry.id)
            }
            .listStyle(.plain)
            .font(.system(size: 11, design: .monospaced))
            .onChange(of: store.entries.count) { _, _ in
                if autoScroll, let last = filtered.last {
                    withAnimation(.none) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    // MARK: Helpers

    private func levelColor(_ level: LogEntry.Level?) -> Color {
        switch level {
        case .debug:   return .gray
        case .info:    return .primary
        case .warning: return .orange
        case .error:   return .red
        case nil:      return .accentColor
        }
    }
}

// MARK: - Log Row

private struct LogRowView: View {
    let entry: LogEntry

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            // Timestamp
            Text(Self.timeFormatter.string(from: entry.date))
                .foregroundColor(.secondary)
                .frame(width: 88, alignment: .leading)

            // Level badge
            Text(entry.level.rawValue)
                .frame(width: 36, alignment: .leading)
                .foregroundColor(levelColor)

            // Message
            Text(entry.message)
                .foregroundColor(messageColor)
                .textSelection(.enabled)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 1)
    }

    private var levelColor: Color {
        switch entry.level {
        case .debug:   return .gray
        case .info:    return .secondary
        case .warning: return .orange
        case .error:   return .red
        }
    }

    private var messageColor: Color {
        switch entry.level {
        case .debug:   return .secondary
        case .info:    return .primary
        case .warning: return .orange
        case .error:   return .red
        }
    }
}
