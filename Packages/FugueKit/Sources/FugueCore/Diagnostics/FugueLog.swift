import Foundation
import OSLog

/// Unified structured `OSLog` loggers across `FugueKit`, the main app, and extensions.
/// All categories share a single subsystem so `OSLogStore` diagnostics capture every subsystem cleanly.
public enum FugueLog {
    public static let subsystem = "com.iosbox.app"

    public static let persistence = Logger(subsystem: subsystem, category: "Persistence")
    public static let keychain = Logger(subsystem: subsystem, category: "Keychain")
    public static let sync = Logger(subsystem: subsystem, category: "Sync")
    public static let backup = Logger(subsystem: subsystem, category: "Backup")
    public static let network = Logger(subsystem: subsystem, category: "Network")
    public static let mcp = Logger(subsystem: subsystem, category: "MCP")
    public static let search = Logger(subsystem: subsystem, category: "Search")
    public static let voice = Logger(subsystem: subsystem, category: "Voice")
    public static let ocr = Logger(subsystem: subsystem, category: "PDFOCR")
}

/// Exports recent in-process `OSLogStore` entries for `FugueLog.subsystem` after passing every
/// line through `EndpointRedactor.redactSecrets(in:)` so no credentials or tokens can leak.
public enum DiagnosticLogExporter {
    public static let maximumExportEntries = 2_000

    public static func collectRedactedText(
        lastHours: Int = 24,
        appVersion: String? = nil,
        now: Date = Date()
    ) throws -> String {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let since = now.addingTimeInterval(-TimeInterval(max(1, lastHours) * 3600))
        let position = store.position(date: since)
        let predicate = NSPredicate(format: "subsystem == %@", FugueLog.subsystem)
        let entries = try store.getEntries(at: position, matching: predicate)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = []
        lines.append("# Fugue Redacted Diagnostics")
        lines.append("# Generated: \(iso.string(from: now))")
        if let appVersion, !appVersion.isEmpty {
            lines.append("# AppVersion: \(appVersion)")
        }
        lines.append("# Subsystem: \(FugueLog.subsystem)")
        lines.append("")

        var collected = 0
        for entry in entries {
            guard let logEntry = entry as? OSLogEntryLog else { continue }
            let timestamp = iso.string(from: logEntry.date)
            let level = levelLabel(logEntry.level)
            let redacted = EndpointRedactor.redactSecrets(in: logEntry.composedMessage)
            lines.append("[\(timestamp)] [\(level)] [\(logEntry.category)] \(redacted)")
            collected += 1
            if collected >= maximumExportEntries { break }
        }

        if collected == 0 {
            lines.append("(No diagnostic entries recorded in this process session.)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func exportTemporaryFile(
        lastHours: Int = 24,
        appVersion: String? = nil,
        directory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date()
    ) throws -> URL {
        let text = try collectRedactedText(lastHours: lastHours, appVersion: appVersion, now: now)
        let stamp = Int(now.timeIntervalSince1970)
        // Uses the "Fugue-" prefix so `iOSBoxApp.cleanupExpiredTemporaryExports()` cleans it automatically.
        let url = directory.appendingPathComponent("Fugue-Diagnostics-\(stamp).log")
        try Data(text.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    private static func levelLabel(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .notice: return "NOTICE"
        case .error: return "ERROR"
        case .fault: return "FAULT"
        default: return "LOG"
        }
    }
}
