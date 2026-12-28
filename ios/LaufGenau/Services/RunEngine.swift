import Foundation

/// Ein GPS-Fix (CoreLocation-freie Kernstruktur — testbar ohne Hardware).
struct LocationFix {
    var point: GeoPoint
    var timestamp: Date
    var accuracyMeters: Double = 10
}

/// Ergebnis einer Fortschritts-Auswertung pro Fix.
struct RunProgress {
    var matchedIndex: Int               // Segment-Index auf der Route
    var distanceAlongMeters: Double     // gelaufene Distanz laut Plan
    var remainingMeters: Double
    var distanceFromRouteMeters: Double
    var isOffRoute: Bool
    var offRouteAlert: Bool             // >40 m für ≥10 s (Navi-Warnung fällig)
    var nextManeuver: Maneuver?
    var distanceToNextManeuver: Double?
}

/// Lauf-Fortschritt auf einer festen Route (PLAN.md §6).
/// Matching nur im Fenster *vor* der letzten Position (kein Zurückspringen),
/// Off-Route mit Hysterese (rein < 25 m, raus > 40 m), Alarm erst nach 10 s.
final class RunEngine {
    private let route: [GeoPoint]
    private let cumulative: [Double]
    private let maneuvers: [Maneuver]
    private var lastIndex = 0
    private var offRouteSince: Date?

    var totalMeters: Double { cumulative.last ?? 0 }

    init(route: [GeoPoint], maneuvers: [Maneuver]) {
        self.route = route
        self.maneuvers = maneuvers
        var cum: [Double] = [0]
        if route.count > 1 {
            for i in 1..<route.count { cum.append(cum[i - 1] + haversineMeters(route[i - 1], route[i])) }
        }
        self.cumulative = cum
    }

    func update(with fix: LocationFix) -> RunProgress {
        guard route.count > 1 else {
            return RunProgress(matchedIndex: 0, distanceAlongMeters: 0, remainingMeters: 0,
                               distanceFromRouteMeters: 0, isOffRoute: false, offRouteAlert: false,
                               nextManeuver: nil, distanceToNextManeuver: nil)
        }

        // Nächstes Segment im Suchfenster (vorwärts) + ggf. globales Fallback.
        let windowEnd = min(route.count - 1, lastIndex + 60)
        var bestIndex = lastIndex, bestDistance = Double.greatestFiniteMagnitude, bestAlong = cumulative[lastIndex]
        for i in lastIndex..<windowEnd {
            let (dist, along) = distanceToSegment(fix.point, route[i], route[i + 1], segmentStartAlong: cumulative[i])
            if dist < bestDistance { bestDistance = dist; bestIndex = i; bestAlong = along }
        }
        if bestDistance > 40 { // weit daneben: global suchen (z. B. nach Abkürzung)
            for i in 0..<(route.count - 1) {
                let (dist, along) = distanceToSegment(fix.point, route[i], route[i + 1], segmentStartAlong: cumulative[i])
                if dist < bestDistance { bestDistance = dist; bestIndex = i; bestAlong = along }
            }
        }
        lastIndex = bestIndex

        // Off-Route-Zustand mit Timer + Hysterese
        var alert = false
        if bestDistance > 40 {
            if offRouteSince == nil { offRouteSince = fix.timestamp }
            alert = fix.timestamp.timeIntervalSince(offRouteSince!) >= 10
        } else if bestDistance < 25 {
            offRouteSince = nil
        }

        let next = maneuvers.first { $0.distanceAlongMeters > bestAlong + 2 }
        return RunProgress(
            matchedIndex: bestIndex,
            distanceAlongMeters: bestAlong,
            remainingMeters: max(0, totalMeters - bestAlong),
            distanceFromRouteMeters: bestDistance,
            isOffRoute: bestDistance > 40,
            offRouteAlert: alert,
            nextManeuver: next,
            distanceToNextManeuver: next.map { $0.distanceAlongMeters - bestAlong }
        )
    }

    /// Abstand Punkt↔Segment in Metern (lokale Projektion) + Distanz entlang.
    private func distanceToSegment(_ p: GeoPoint, _ a: GeoPoint, _ b: GeoPoint, segmentStartAlong: Double) -> (Double, Double) {
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = 111_320.0 * cos(p.latitude * .pi / 180)
        func xy(_ q: GeoPoint) -> (x: Double, y: Double) {
            ((q.longitude - p.longitude) * metersPerDegLon, (q.latitude - p.latitude) * metersPerDegLat)
        }
        let (ax, ay) = xy(a); let (bx, by) = xy(b)
        let dx = bx - ax, dy = by - ay
        let lengthSquared = dx * dx + dy * dy
        let t = lengthSquared > 0 ? max(0, min(1, -(ax * dx + ay * dy) / lengthSquared)) : 0
        let closestX = ax + t * dx, closestY = ay + t * dy
        let dist = sqrt(closestX * closestX + closestY * closestY)
        let segmentLength = haversineMeters(a, b)
        return (dist, segmentStartAlong + t * segmentLength)
    }
}
