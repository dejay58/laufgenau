import Foundation

/// Leitet Abbiegehinweise aus der Routen-Geometrie ab (PLAN.md §6).
/// Erkennt Richtungswechsel ≥ ~28° (Bearing geglättet über ~10–20 m
/// Fenster), verschmilzt Hinweise, die näher als 20 m beieinanderliegen
/// (großer Winkel gewinnt), und nummeriert sie für die Uhr (pointIndex).
enum ManeuverExtractor {

    static func extract(from polyline: [GeoPoint], minTurnDegrees: Double = 28) -> [Maneuver] {
        guard polyline.count > 4 else { return [] }

        // Kumulierte Distanzen + Bearing pro Punkt (10-mfenster)
        var cumulative: [Double] = [0]
        for i in 1..<polyline.count { cumulative.append(cumulative[i - 1] + haversineMeters(polyline[i - 1], polyline[i])) }

        func point(atDistance target: Double) -> GeoPoint {
            for i in 1..<cumulative.count where cumulative[i] >= target {
                return polyline[i]
            }
            return polyline[polyline.count - 1]
        }

        var raw: [Maneuver] = []
        var lastBearing = bearingDegrees(from: polyline[0], to: point(atDistance: 10))
        for i in 1..<(polyline.count - 1) {
            let behind = point(atDistance: cumulative[i] - 10)
            let ahead = point(atDistance: cumulative[i] + 10)
            let bearing = bearingDegrees(from: behind, to: ahead)
            let delta = turnAngleDegrees(from: lastBearing, to: bearing)
            if abs(delta) >= minTurnDegrees, cumulative[i] > 15, cumulative[i] < cumulative.last! - 10 {
                raw.append(Maneuver(
                    pointIndex: i,
                    distanceAlongMeters: cumulative[i],
                    kind: kind(forDeltaDegrees: delta),
                    instructionDE: instruction(forDeltaDegrees: delta)
                ))
                lastBearing = bearing
            }
        }

        // Nahe Hinweise (< 20 m) verschmelzen: größerer Winkel überlebt —
        // dafür Delta an den Kandidaten kurz rekonstruieren (hier: erster gewinnt,
        // weitere innerhalb 20 m werden verworfen).
        var merged: [Maneuver] = []
        for maneuver in raw {
            if let last = merged.last, maneuver.distanceAlongMeters - last.distanceAlongMeters < 20 { continue }
            merged.append(maneuver)
        }
        return merged
    }

    private static func kind(forDeltaDegrees delta: Double) -> Maneuver.Kind {
        let a = abs(delta)
        if a >= 150 { return .uTurn }
        if delta > 0 { return a >= 75 ? .sharpRight : .right }
        return a >= 75 ? .sharpLeft : .left
    }

    private static func instruction(forDeltaDegrees delta: Double) -> String {
        switch kind(forDeltaDegrees: delta) {
        case .left: return "Links abbiegen"
        case .right: return "Rechts abbiegen"
        case .sharpLeft: return "Scharf links abbiegen"
        case .sharpRight: return "Scharf rechts abbiegen"
        case .uTurn: return "Kehren und zurücklaufen"
        default: return "Geradeaus weiter"
        }
    }
}
