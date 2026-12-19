import Foundation
import os.log

public enum DebugLogLevel: String, Sendable, CaseIterable {
    case debug = "DBG"
    case info = "INF"
    case warn = "WRN"
    case error = "ERR"
}

public struct DebugLogEntry: Sendable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let level: DebugLogLevel
    public let category: String
    public let message: String

    public init(level: DebugLogLevel, category: String, message: String) {
        self.id = UUID()
        self.timestamp = Date()
        self.level = level
        self.category = category
        self.message = message
    }

    public func formattedLine(using formatter: DateFormatter) -> String {
        "[\(formatter.string(from: timestamp))] [\(level.rawValue)] [\(category)] \(message)"
    }
}

/// Thread-safe in-memory ring buffer logger for the collapsible in-app Debug Panel + OSLog.
public final class DebugLogger: @unchecked Sendable {
    public static let shared = DebugLogger()

    public static let didAppendNotification = Notification.Name("LumixFast.DebugLogger.didAppend")

    private let lock = NSLock()
    private var entries: [DebugLogEntry] = []
    private let maxEntries = 800
    private let osLogger = Logger(subsystem: "com.lumixfast.app", category: "LumixFast")
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private init() {}

    public func log(_ level: DebugLogLevel, category: String, _ message: String) {
        let entry = DebugLogEntry(level: level, category: category, message: message)
        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        lock.unlock()

        switch level {
        case .debug:
            osLogger.debug("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .info:
            osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .warn:
            osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .error:
            osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didAppendNotification, object: entry)
        }
    }

    public func debug(_ category: String, _ message: String) {
        log(.debug, category: category, message)
    }

    public func info(_ category: String, _ message: String) {
        log(.info, category: category, message)
    }

    public func warn(_ category: String, _ message: String) {
        log(.warn, category: category, message)
    }

    public func error(_ category: String, _ message: String) {
        log(.error, category: category, message)
    }

    public func allEntries() -> [DebugLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didAppendNotification, object: nil)
        }
    }

    public func exportText(minLevel: DebugLogLevel? = nil) -> String {
        let snapshot = allEntries()
        lock.lock()
        let f = timeFormatter
        let lines = snapshot.compactMap { entry -> String? in
            if let minLevel, !matches(entry.level, minLevel: minLevel) {
                return nil
            }
            return entry.formattedLine(using: f)
        }
        lock.unlock()
        return lines.joined(separator: "\n")
    }

    public func formatEntry(_ entry: DebugLogEntry) -> String {
        lock.lock()
        defer { lock.unlock() }
        return entry.formattedLine(using: timeFormatter)
    }

    private func matches(_ level: DebugLogLevel, minLevel: DebugLogLevel) -> Bool {
        func rank(_ l: DebugLogLevel) -> Int {
            switch l {
            case .debug: return 0
            case .info: return 1
            case .warn: return 2
            case .error: return 3
            }
        }
        return rank(level) >= rank(minLevel)
    }
}
