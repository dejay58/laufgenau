import Foundation

/// Erstellt aus einer bereits gerouteten Polyline einfache Kandidaten, ohne
/// neue geografische Kanten zu erfinden.
///
/// Die internen Rundkurs-Wegpunkte sind Suchhilfen, keine vom Benutzer
/// ausdrücklich verlangten Zwischenstopps. Wenn ein Routing-Lauf einen
/// Umweg oder einen Hin- und Rückweg enthält, kann derselbe Weg an einem
/// exakt wiederholten Routing-Knoten abgekürzt werden. Jeder behaltene
/// Segment muss anschließend auch in der Rohroute in derselben Richtung
/// vorhanden sein.
enum RouteSimplifier {
    enum CandidateKind: String, Sendable {
        case open
        case closed
    }

    struct Candidate: Sendable {
        let polyline: [GeoPoint]
        let kind: CandidateKind
    }

    /// Entfernt geschlossene Teilwege zwischen exakt gleichen Punkten.
    /// Start und Ende des offenen Eingangswegs bleiben erhalten.
    static func eraseExactLoops(_ points: [GeoPoint]) -> [GeoPoint] {
        guard points.count > 2 else { return points }
        var stack: [GeoPoint] = []
        var positions: [GeoPoint: Int] = [:]

        for point in points {
            if let existing = positions[point] {
                let removeStart = existing + 1
                guard removeStart < stack.count else { continue }
                for removed in stack[removeStart...] {
                    positions.removeValue(forKey: removed)
                }
                stack.removeSubrange(removeStart...)
            } else {
                positions[point] = stack.count
                stack.append(point)
            }
        }
        return stack
    }

    /// Prüft, ob jeder Segment des Kandidaten wörtlich als gerichtete Kante
    /// in der Rohroute vorkommt. Das verhindert erfundene Sprünge zwischen
    /// nahe beieinanderliegenden, aber verschiedenen Routing-Knoten.
    static func containsOnlyOriginalEdges(
        _ raw: [GeoPoint],
        _ candidate: [GeoPoint]
    ) -> Bool {
        guard raw.count > 1, candidate.count > 1 else { return false }
        var edges: [GeoPoint: Set<GeoPoint>] = [:]
        for index in 1..<raw.count {
            edges[raw[index - 1], default: []].insert(raw[index])
        }
        for index in 1..<candidate.count {
            guard edges[candidate[index - 1]]?.contains(candidate[index]) == true else {
                return false
            }
        }
        return true
    }

    /// Liefert offene und geschlossene bereinigte Kandidaten. Für geschlossene
    /// Wege werden alle Rückkehrpunkte zum Start innerhalb einer kleinen
    /// Snap-Toleranz betrachtet. Der tatsächlich zurückgegebene Endpunkt bleibt
    /// unverändert; dadurch bleibt auch ein kleiner Endabstand sichtbar.
    static func simplifiedCandidates(
        from raw: [GeoPoint],
        endpointToleranceMeters: Double = 5
    ) -> [Candidate] {
        guard raw.count >= 4 else { return [] }
        var result: [Candidate] = []
        let tolerance = min(35, max(0, endpointToleranceMeters))

        func add(_ candidate: [GeoPoint], kind: CandidateKind) {
            // Mindestens drei echte Eckpunkte und drei Segmente. Dadurch
            // wird ein dreipunktiger Hin- und Rückweg nicht als Runde
            // durchgehen, auch wenn das grobe Raster ihn nicht erkennt.
            guard candidate.count >= 4, Set(candidate).count >= 3 else { return }
            guard RouteSimplifier.containsOnlyOriginalEdges(raw, candidate) else { return }
            if !result.contains(where: { $0.polyline == candidate }) {
                result.append(Candidate(polyline: candidate, kind: kind))
            }
        }

        // Offene Route: Endpunkt und Startpunkt werden ausdrücklich
        // erhalten. Das ist der normale Fall für einen erlaubten Endabstand.
        let opened = eraseExactLoops(raw)
        add(opened, kind: .open)

        // Geschlossene oder nahezu geschlossene Route: jede Rückkehr zum
        // Start kann einen anderen einfachen Kreis enthalten. Die Rohroute
        // kann mehrere solcher Rückkehrpunkte besitzen.
        // Auch bei Toleranz null ist ein exakt geschlossener Eingang relevant.
        // Die Schleife wird deshalb nicht an eine positive Snap-Toleranz
        // gebunden.
        for end in 1..<raw.count where haversineMeters(raw[0], raw[end]) <= tolerance {
            let interior = Array(raw[..<end])
            guard interior.count >= 3 else { continue }
            let erased = eraseExactLoops(interior)
            guard let last = erased.last, last == interior.last else { continue }
            var candidate = erased
            candidate.append(raw[end])
            // Nur consecutive Duplikate entfernen; Koordinaten selbst
            // werden nie verändert oder interpoliert.
            var deduplicated: [GeoPoint] = []
            for point in candidate {
                if deduplicated.last == point { continue }
                deduplicated.append(point)
            }
            add(deduplicated, kind: .closed)
        }
        return result
    }
}
