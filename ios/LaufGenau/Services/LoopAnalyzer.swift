import Foundation

/// Ergebnis der Runden-Prüfung nach der strikten Nutzer-Definition:
/// Eine echte Runde berührt jede Straße und jeden Ort nur EINMAL —
/// Start und Ziel sind die einzige erlaubte Ausnahme. Bei einem
/// einstellbaren Endabstand müssen Start und Ziel außerdem nahe genug
/// beieinanderliegen.
struct LoopAnalysis: Equatable, Sendable {
    var repeatedEdgeCount: Int = 0
    var revisitedCellCount: Int = 0
    var isSimpleLoop: Bool = true
    var startEndGapMeters: Double = 0
    var selfIntersectionCount: Int = 0

    init(
        repeatedEdgeCount: Int = 0,
        revisitedCellCount: Int = 0,
        isSimpleLoop: Bool = true,
        startEndGapMeters: Double = 0,
        selfIntersectionCount: Int = 0
    ) {
        self.repeatedEdgeCount = repeatedEdgeCount
        self.revisitedCellCount = revisitedCellCount
        self.isSimpleLoop = isSimpleLoop
        self.startEndGapMeters = startEndGapMeters
        self.selfIntersectionCount = selfIntersectionCount
    }

    func isValidLoop(maxStartEndGapMeters: Double) -> Bool {
        isSimpleLoop && startEndGapMeters <= maxStartEndGapMeters
    }
}

enum LoopAnalyzer {

    /// Prüft die Polyline auf wiederholte Abschnitte/Punkte und auf
    /// Selbstkreuzungen. Dazu wird alle ~10 m abgetastet und in ein Raster
    /// (~3 m) einsortiert. Das feine Raster vermeidet, dass nahe
    /// parallele Straßen fälschlich als wiederholte Straße gelten:
    /// - repeatedEdgeCount: Abschnitte, die im Raster mehrfach vorkommen
    /// - revisitedCellCount: Rasterzellen, die außerhalb von Start/Ziel
    ///   mehrfach besucht werden
    /// - selfIntersectionCount: echte Kreuzungen nicht benachbarter Segmente
    ///
    /// Start und Ziel sind die einzige Ausnahme: Liegen sie in derselben
    /// Zelle, sind zwei Endpoint-Besuche erlaubt; bei verschiedenen Zellen
    /// bleibt jede Zelle auf einen Besuch begrenzt. Alle weiteren Besuche
    /// derselben Zelle zählen als Wiederholung.
    static func analyze(polyline: [GeoPoint], stepMeters: Double = 10) -> LoopAnalysis {
        guard polyline.count > 1 else { return LoopAnalysis(isSimpleLoop: false) }
        let points = resampled(polyline, stepMeters: stepMeters)
        guard points.count > 2 else {
            return LoopAnalysis(
                isSimpleLoop: false,
                startEndGapMeters: haversineMeters(polyline.first!, polyline.last!)
            )
        }

        func cell(_ point: GeoPoint) -> String {
            "\(Int((point.latitude / 0.00003).rounded())),\(Int((point.longitude / 0.00003).rounded()))"
        }

        let firstCell = cell(points.first!)
        let lastCell = cell(points.last!)
        var runs: [String: Int] = [:]
        var previousCell: String?
        for point in points {
            let key = cell(point)
            if key != previousCell {
                runs[key, default: 0] += 1
                previousCell = key
            }
        }

        var revisitedCellCount = 0
        for (key, count) in runs {
            // Start und Ziel sind die einzigen erlaubten Doppelbesuche.
            // Sind beide in derselben Zelle, sind zwei Besuche erlaubt.
            // Normal darf jede Zelle einmal besucht werden. Nur wenn
            // Start und Ziel in derselben Zelle liegen, sind zwei
            // Endpoint-Besuche erlaubt; bei verschiedenen Zellen bleibt
            // die erlaubte Anzahl jeweils eins.
            let allowedVisits = (key == firstCell && firstCell == lastCell) ? 2 : 1
            revisitedCellCount += max(0, count - allowedVisits)
        }

        var edgeCounts: [String: Int] = [:]
        for index in 0..<(points.count - 1) {
            let a = cell(points[index])
            let b = cell(points[index + 1])
            guard a != b else { continue }
            let key = a < b ? "\(a)|\(b)" : "\(b)|\(a)"
            edgeCounts[key, default: 0] += 1
        }
        let repeatedEdgeCount = edgeCounts.values.reduce(0) { $0 + max(0, $1 - 1) }

        let gap = haversineMeters(points.first!, points.last!)
        let intersections = selfIntersections(of: points)
        return LoopAnalysis(
            repeatedEdgeCount: repeatedEdgeCount,
            revisitedCellCount: revisitedCellCount,
            isSimpleLoop: repeatedEdgeCount == 0 && revisitedCellCount == 0 && intersections == 0,
            startEndGapMeters: gap,
            selfIntersectionCount: intersections
        )
    }

    /// Einfache geometrische Kreuzungserkennung in einem lokalen Meter-System.
    /// Bei sehr langen Routen wird sie bewusst übersprungen; die Raster- und
    /// Kantenprüfung bleibt dort aktiv und vermeidet ein O(n²)-Engpass.
    private static func selfIntersections(of points: [GeoPoint]) -> Int {
        guard points.count > 3, points.count <= 1200 else { return 0 }
        let origin = points[0]
        let metersPerDegreeLatitude = 111_320.0
        let metersPerDegreeLongitude = 111_320.0 * cos(origin.latitude * .pi / 180)

        func xy(_ point: GeoPoint) -> (x: Double, y: Double) {
            (
                (point.longitude - origin.longitude) * metersPerDegreeLongitude,
                (point.latitude - origin.latitude) * metersPerDegreeLatitude
            )
        }
        func cross(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double),
                   _ c: (x: Double, y: Double)) -> Double {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        func properIntersection(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double),
                                _ c: (x: Double, y: Double), _ d: (x: Double, y: Double)) -> Bool {
            let abC = cross(a, b, c), abD = cross(a, b, d)
            let cdA = cross(c, d, a), cdB = cross(c, d, b)
            let epsilon = 0.0001
            return ((abC > epsilon && abD < -epsilon) || (abC < -epsilon && abD > epsilon))
                && ((cdA > epsilon && cdB < -epsilon) || (cdA < -epsilon && cdB > epsilon))
        }

        let coordinates = points.map { xy($0) }
        let segmentCount = coordinates.count - 1
        let closedAtEndpoints = haversineMeters(points.first!, points.last!) <= 20
        var count = 0
        for first in 0..<segmentCount {
            guard first + 2 < segmentCount else { continue }
            for second in (first + 2)..<segmentCount {
                // Benachbarte Segmente und die schließende Kante einer
                // geschlossenen Schleife haben einen gemeinsamen Endpunkt.
                if first == 0 && second == segmentCount - 1 && closedAtEndpoints { continue }
                if properIntersection(coordinates[first], coordinates[first + 1],
                                      coordinates[second], coordinates[second + 1]) {
                    count += 1
                }
            }
        }
        return count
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
