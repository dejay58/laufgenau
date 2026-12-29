import Foundation

/// Kategorien für die strukturierte Diagnose. Die Einträge enthalten bewusst
/// keine Koordinaten, Wegpunktlisten, Zugangsdaten oder rohen HTTP-Antworten.
enum DiagnosticCategory: String, Sendable {
    case generation
    case routing
    case geometry
    case distance
    case elevation
    case scoring
    case upload
    case settings
}

private struct DiagnosticEntry: Encodable {
    let timestamp: String
    let sessionID: String
    let requestID: String?
    let category: String
    let event: String
    let fields: [String: String]
}

/// Kleine, persistente JSONL-Logdatei. Der Ringpuffer begrenzt die Datei auf
/// 800 Einträge; dadurch wächst sie auch nach langer Nutzung nicht unbegrenzt.
/// Das Schreiben erfolgt synchron unter einem Lock, damit ein Upload immer eine
/// vollständig geschriebene Datei erhält.
final class DiagnosticLogger: @unchecked Sendable {
    static let shared = DiagnosticLogger()

    private let lock = NSLock()
    private let sessionID = UUID().uuidString
    private let storageURL: URL
    private var lines: [String] = []
    private let maximumEntries = 800

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = base.appendingPathComponent("RunningMaps/Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storageURL = directory.appendingPathComponent("diagnostics.jsonl")

        if let data = try? Data(contentsOf: storageURL),
           let text = String(data: data, encoding: .utf8) {
            lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            if lines.count > maximumEntries {
                lines = Array(lines.suffix(maximumEntries))
            }
        }
        if !FileManager.default.fileExists(atPath: storageURL.path) {
            try? Data().write(to: storageURL)
        }
    }

    func record(
        category: DiagnosticCategory,
        event: String,
        requestID: String? = nil,
        fields: [String: String] = [:]
    ) {
        // ISO8601 mit Millisekunden macht parallele Routing-Versuche eindeutig
        // zuordenbar, ohne den Startpunkt oder die Route zu protokollieren.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entry = DiagnosticEntry(
            timestamp: formatter.string(from: Date()),
            sessionID: sessionID,
            requestID: requestID,
            category: category.rawValue,
            event: event,
            fields: fields
        )
        guard let data = try? JSONEncoder().encode(entry),
              let line = String(data: data, encoding: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
        if lines.count > maximumEntries {
            lines = Array(lines.suffix(maximumEntries))
        }
        let content = lines.joined(separator: "\n") + "\n"
        try? Data(content.utf8).write(to: storageURL, options: .atomic)
    }

    /// Die Datei wird nach jedem Eintrag atomar geschrieben. Diese Funktion
    /// synchronisiert deshalb nur noch den Zugriff auf den Dateipfad.
    func logURL() -> URL {
        lock.lock()
        defer { lock.unlock() }
        return storageURL
    }

    func entryCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return lines.count
    }
}

/// Fehlercodes ohne sensible NetzwerkDetails. Insbesondere werden URLs und
/// rohe Fehlerbeschreibungen nicht in die Diagnose geschrieben.
enum DiagnosticErrorCode {
    static func routing(_ error: Error) -> String {
        if let routingError = error as? RoutingError {
            switch routingError {
            case .badURL: return "bad_url"
            case .httpError: return "http_error"
            case .serverBusy(let statusCode): return "server_busy_\(statusCode)"
            case .noRoute: return "no_route"
            case .heightDataUnavailable: return "height_data_unavailable"
            case .timeout: return "timeout"
            case .offline: return "offline"
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return "url_error_\(nsError.code)"
        }
        return "error_\(String(describing: type(of: error)))"
    }

    static func upload(_ error: Error, redacting secrets: [String] = []) -> String {
        let nsError = error as NSError
        return "domain=\(nsError.domain),code=\(nsError.code)"
    }

    static func uploadMessage(_ error: Error, redacting secrets: [String] = []) -> String {
        var text = error.localizedDescription
        for secret in secrets where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "[redacted]")
        }
        // Sehr lange Serverantworten werden gekürzt; Zugangsdaten werden oben
        // ausdrücklich entfernt, bevor der Text überhaupt protokolliert wird.
        return String(text.prefix(300))
    }
}
