import Foundation
import Combine

// MARK: - Log Entry

struct LogEntry: Identifiable, Sendable {
    let id:      UUID   = UUID()
    let date:    Date
    let level:   Level
    let message: String

    enum Level: String, Sendable {
        case debug   = "DEBUG"
        case info    = "INFO"
        case warning = "WARN"
        case error   = "ERROR"
    }
}

// MARK: - Log Store

/// In-memory ring buffer of log entries. Entries are appended from any
/// thread via the nonisolated `post` method; mutations always land on
/// the main actor so SwiftUI can observe them.
@MainActor
final class LogStore: ObservableObject {

    static let shared = LogStore()

    @Published private(set) var entries: [LogEntry] = []

    private let maxEntries = 2_000

    private init() {}

    /// Nonisolated entry point callable from any isolation context.
    /// Builds the entry synchronously then hops to @MainActor to mutate.
    nonisolated static func post(_ message: String, level: LogEntry.Level) {
        let entry = LogEntry(date: Date(), level: level, message: message)
        Task { @MainActor in
            let store = LogStore.shared
            store.entries.append(entry)
            if store.entries.count > store.maxEntries {
                store.entries.removeFirst(store.entries.count - store.maxEntries)
            }
        }
    }

    func clear() { entries.removeAll() }
}
