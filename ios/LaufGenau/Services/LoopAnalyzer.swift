import Foundation

/// Ergebnis der Runden-Prüfung nach der strikten Nutzer-Definition:
/// Eine echte Runde berührt jede Straße und jeden Ort nur EINMAL —
/// egal in welche Richtung. Dieselbe Straße in Gegenrichtung erneut
/// zu laufen (Out-and-back), einen Abschnitt zu wiederholen oder sich
/// selbst zu kreuzen/wiederzubesuchen macht sie zu keiner echten Runde.
struct LoopAnalysis: Equatable {
    var repeatedEdgeCount: Int = 0
    var revisitedCellCount: Int = 0
    var isSimpleLoop: Bool = true
}

enum LoopAnalyzer {

    /// Prüft die Polyline auf wiederholte Abschnitte/Punkte.
    /// Dazu wird alle ~10 m abgetastet und in ein Raster (~13 m) einsortiert:
    /// - repeatedEdgeCount: Abschnitte, die im Raster mehrfach vorkommen
    /// - revisitedCellCount: Rasterzellen, die in getrennten Läufen
    ///   mehrfach besucht werden (Start=Ziel wird als ein Besuch gezählt)
    static func analyze(polyline: [GeoPoint], stepMeters: Double = 10) -> LoopAnalysis {
        guard polyline.count > 1 else { return LoopAnalysis() }
        let points = resampled(polyline, stepMeters: stepMeters)
        guard points.count > 2 else { return LoopAnalysis() }

        func cell(_ point: GeoPoint) -> String {
            "\(Int((point.latitude / 0.00012).rounded())),\(Int((point.longitude / 0.00012).rounded()))"
        }

        var runs: [String: Int] = [:]
        var previousCell: String?
        for point in points {
            let key = cell(point)
            if key != previousCell {
                runs[key, default: 0] += 1
                previousCell = key
            }
        }
        if let first = points.first, let last = points.last, cell(first) == cell(last) {
            runs[cell(first), default: 0] -= 1
        }
        let revisitedCellCount = runs.values.filter { $0 > 1 }.count

        var edgeCounts: [String: Int] = [:]
        for index in 0..<(points.count - 1) {
            let a = cell(points[index])
            let b = cell(points[index + 1])
            guard a != b else { continue }
            let key = a < b ? "\(a)|\(b)" : "\(b)|\(a)"
            edgeCounts[key, default: 0] += 1
        }
        let repeatedEdgeCount = edgeCounts.values.reduce(0) { $0 + max(0, $1 - 1) }

        return LoopAnalysis(
            repeatedEdgeCount: repeatedEdgeCount,
            revisitedCellCount: revisitedCellCount,
            isSimpleLoop: repeatedEdgeCount == 0 && revisitedCellCount == 0
        )
    }

    /// Polyline linear alle `stepMeters` neu abtasten (inkl. Endpunkt).
    private static func resampled(_ polyline: [GeoPoint], stepMeters: Double) -> [GeoPoint] {
        var result: [GeoPoint] = [polyline[0]]
        var nextAt = stepMeters
        var accumulated = 0.0
        for index in 1..<polyline.count {
            let a = polyline[index - 1]
            let b = polyline[index]
            let segment = haversineMeters(a, b)
            guard segment > 0 else { continue }
            while nextAt <= accumulated + segment {
                let t = (nextAt - accumulated) / segment
                result.append(GeoPoint(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t
                ))
                nextAt += stepMeters
            }
            accumulated += segment
        }
        if let end = polyline.last, result.last != end {
            result.append(end)
        }
        return result
    }
}
