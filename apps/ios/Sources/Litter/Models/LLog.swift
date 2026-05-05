import Foundation
import OSLog
import UIKit

enum LLog {
    private static let subsystemRoot = Bundle.main.bundleIdentifier ?? "com.sigkitten.litter"
    private nonisolated(unsafe) static var bootstrapped = false
    private nonisolated(unsafe) static var diagnosticsFileURL: URL?
    private static let diagnosticsQueue = DispatchQueue(label: "com.sigkitten.litter.diagnostics-log")
    private static let maxDiagnosticsFileBytes: UInt64 = 2_000_000

    static func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true

        let codexHome = resolveCodexHome()
        setenv("CODEX_HOME", codexHome.path, 1)

        let diagnosticsDirectory = resolveDiagnosticsDirectory()
        diagnosticsFileURL = diagnosticsDirectory.appendingPathComponent("litter-current.log")
        appendDiagnosticsLine("---- Litter launched \(isoTimestamp()) ----")
    }

    static func trace(_ subsystem: String, _ message: String, fields: [String: Any] = [:], payloadJson: String? = nil) {
        emit(level: .debug, subsystem: subsystem, message: message, fields: fields, payloadJson: payloadJson)
    }

    static func debug(_ subsystem: String, _ message: String, fields: [String: Any] = [:], payloadJson: String? = nil) {
        emit(level: .debug, subsystem: subsystem, message: message, fields: fields, payloadJson: payloadJson)
    }

    static func info(_ subsystem: String, _ message: String, fields: [String: Any] = [:], payloadJson: String? = nil) {
        emit(level: .info, subsystem: subsystem, message: message, fields: fields, payloadJson: payloadJson)
    }

    static func warn(_ subsystem: String, _ message: String, fields: [String: Any] = [:], payloadJson: String? = nil) {
        emit(level: .default, subsystem: subsystem, message: message, fields: fields, payloadJson: payloadJson)
    }

    static func error(_ subsystem: String, _ message: String, error: Error? = nil, fields: [String: Any] = [:], payloadJson: String? = nil) {
        var allFields = fields
        if let error {
            allFields["error"] = error.localizedDescription
        }
        emit(level: .error, subsystem: subsystem, message: message, fields: allFields, payloadJson: payloadJson)
    }

    private static func emit(level: OSLogType, subsystem: String, message: String, fields: [String: Any], payloadJson: String?) {
        let logger = Logger(subsystem: subsystemRoot, category: subsystem)
        #if DEBUG
        let rendered = render(message: message, fields: fields, payloadJson: payloadJson)
        mirrorToStderr(level: level, subsystem: subsystem, rendered: rendered)
        #else
        let rendered: String = level == .debug
            ? message
            : render(message: message, fields: fields, payloadJson: payloadJson)
        #endif
        appendDiagnosticsLine("[\(isoTimestamp())][\(levelName(for: level))][\(subsystem)] \(rendered)")

        switch level {
        case .debug:
            logger.debug("\(rendered, privacy: .public)")
        case .info:
            logger.info("\(rendered, privacy: .public)")
        case .error, .fault:
            logger.error("\(rendered, privacy: .public)")
        default:
            logger.log(level: level, "\(rendered, privacy: .public)")
        }
    }

    #if DEBUG
    private static func mirrorToStderr(level: OSLogType, subsystem: String, rendered: String) {
        fputs("[LLog][\(levelName(for: level))][\(subsystem)] \(rendered)\n", stderr)
    }
    #endif

    static func exportDiagnostics(summary: [String: Any] = [:]) throws -> URL {
        bootstrap()
        diagnosticsQueue.sync {}

        let exportDirectory = resolveDiagnosticsExportDirectory()
        let exportURL = exportDirectory.appendingPathComponent("litter-diagnostics-\(filenameTimestamp()).log")
        let currentLogURL = diagnosticsFileURL ?? resolveDiagnosticsDirectory().appendingPathComponent("litter-current.log")
        let logText = (try? String(contentsOf: currentLogURL, encoding: .utf8)) ?? ""
        let header = diagnosticsHeader(summary: summary)
        let text = """
        \(header)

        ---- Recent app log ----
        \(logText)
        """
        try redact(text).write(to: exportURL, atomically: true, encoding: .utf8)
        return exportURL
    }

    static func redactForDiagnostics(_ text: String) -> String {
        redact(text)
    }

    private static func render(message: String, fields: [String: Any], payloadJson: String?) -> String {
        var parts = [message]
        if let fieldsJson = jsonString(from: fields) {
            parts.append("fields=\(fieldsJson)")
        }
        if let payloadJson, !payloadJson.isEmpty {
            parts.append("payload=\(payloadJson)")
        }
        return parts.joined(separator: " ")
    }

    private static func appendDiagnosticsLine(_ line: String) {
        let url = diagnosticsFileURL ?? resolveDiagnosticsDirectory().appendingPathComponent("litter-current.log")
        diagnosticsFileURL = url
        let redactedLine = redact(line)
        diagnosticsQueue.async {
            let manager = FileManager.default
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            rotateDiagnosticsLogIfNeeded(at: url)
            let data = Data((redactedLine + "\n").utf8)
            if manager.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: [.atomic])
            }
        }
    }

    private static func rotateDiagnosticsLogIfNeeded(at url: URL) {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize,
              UInt64(size) > maxDiagnosticsFileBytes else {
            return
        }
        let archivedURL = url.deletingLastPathComponent().appendingPathComponent("litter-previous.log")
        let manager = FileManager.default
        try? manager.removeItem(at: archivedURL)
        try? manager.moveItem(at: url, to: archivedURL)
    }

    private static func resolveCodexHome() -> URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let codexHome = base.appendingPathComponent("codex", isDirectory: true)
        try? FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        return codexHome
    }

    private static func resolveDiagnosticsDirectory() -> URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = base.appendingPathComponent("Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func resolveDiagnosticsExportDirectory() -> URL {
        let base =
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = base.appendingPathComponent("Litter Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func jsonString(from fields: [String: Any]) -> String? {
        guard !fields.isEmpty, JSONSerialization.isValidJSONObject(fields) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func diagnosticsHeader(summary: [String: Any]) -> String {
        var fields: [String: Any] = [
            "createdAt": isoTimestamp(),
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? "",
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            "systemName": UIDevice.current.systemName,
            "systemVersion": UIDevice.current.systemVersion,
            "deviceModel": UIDevice.current.model
        ]
        fields.merge(summary) { _, new in new }
        let json = jsonString(from: fields) ?? "{}"
        return """
        ---- Litter diagnostics ----
        \(json)
        """
    }

    private static func levelName(for level: OSLogType) -> String {
        switch level {
        case .debug:
            return "DEBUG"
        case .info:
            return "INFO"
        case .error:
            return "ERROR"
        case .fault:
            return "FAULT"
        default:
            return "LOG"
        }
    }

    private static func isoTimestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func filenameTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    private static func redact(_ text: String) -> String {
        let patterns: [(String, String)] = [
            (#"(?i)(OPENAI_API_KEY\s*[:=]\s*)([^\s,"'}]+)"#, "$1<redacted>"),
            (#"(?i)(Authorization\s*[:=]\s*Bearer\s+)([^\s,"'}]+)"#, "$1<redacted>"),
            (#"(?i)("?(?:password|passphrase|privateKeyPem|accessToken|authToken|apiKey)"?\s*[:=]\s*"?)((?:[^"\s,}])+)"#, "$1<redacted>")
        ]
        return patterns.reduce(text) { current, pair in
            replacingMatches(in: current, pattern: pair.0, template: pair.1)
        }
    }

    private static func replacingMatches(in text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
