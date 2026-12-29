import Foundation

/// Sammelt Zähler für eine einzelne Routenerzeugung und schreibt gleichzeitig
/// strukturierte Einträge in die persistente Logdatei. Die Klasse ist für die
/// parallelen Heading-Batches thread-sicher; sie speichert keine GeoPoints.
final class RouteDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private let requestID: String
    private var counters: [String: Int] = [:]

    init(requestID: String) {
        self.requestID = requestID
    }

    func record(
        _ category: DiagnosticCategory,
        _ event: String,
        fields: [String: String] = [:],
        countAsCounter: Bool = true
    ) {
        if countAsCounter {
            increment(event)
        }
        DiagnosticLogger.shared.record(
            category: category,
            event: event,
            requestID: requestID,
            fields: fields
        )
    }

    func increment(_ event: String, by amount: Int = 1) {
        lock.lock()
        counters[event, default: 0] += amount
        lock.unlock()
    }

    func value(_ event: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counters[event] ?? 0
    }

    func snapshot() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return counters
    }
}
