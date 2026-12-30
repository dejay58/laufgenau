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
        let simplified: Bool

        init(polyline: [GeoPoint], kind: CandidateKind, simplified: Bool = true) {
            self.polyline = polyline
            self.kind = kind
            self.simplified = simplified
        }
    }

    /// Entfernt geschlossene Teilwege zwischen exakt gleichen Punkten.
    /// Start und Ende des Eingangswegs bleiben ausdrücklich erhalten.
    ///
    /// Ein erneuter Startpunkt ist eine Grenze eines geschlossenen Teilwegs,
    /// kein Grund, den gesamten Weg davor zu löschen. In diesem Fall bleibt
    /// die Eingangsroute unverändert; die einzelnen Start-zu-Start-Abschnitte
    /// werden von `simplifiedCandidates` separat betrachtet.
    static func eraseExactLoops(_ points: [GeoPoint]) -> [GeoPoint] {
        guard points.count > 2 else { return points }
        let first = points[0]
        let last = points.last!
        let interiorEnd = points.count - 1

        // Bei einem wiederholten Startpunkt wäre das standardmäßige Loop
        // Erasing ohne Schutz genau die Kollapse-Quelle: Es kann den kompletten
        // Weg bis auf den Start entfernen. Die konservative Variante behält die
        // Originalroute und liefert keinen erfundenen oder verkürzten Weg.
        if points[1..<interiorEnd].contains(first) { return points }

        var stack: [GeoPoint] = [first]
        var positions: [GeoPoint: Int] = [first: 0]

        // Den letzten Punkt nicht in die Schleifenlöschung einbeziehen. Er muss
        // auch dann als Endpunkt erhalten bleiben, wenn er schon früher kam.
        for index in 1..<interiorEnd {
            let point = points[index]
            if let existing = positions[point] {
                guard existing > 0 else { return points }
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

        if stack.last != last || positions[last] != nil {
            stack.append(last)
        }
        // Nur consecutive Duplikate entfernen; keine Koordinate verändern.
        var result: [GeoPoint] = []
        for point in stack where result.last != point {
            result.append(point)
        }
        // Ein Schutz gegen erfundene Sprünge auch am Ende der Bereinigung.
        guard containsOnlyOriginalEdges(points, result) else { return points }
        return result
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

        func deduplicated(_ candidate: [GeoPoint]) -> [GeoPoint] {
            var result: [GeoPoint] = []
            for point in candidate where result.last != point {
                result.append(point)
            }
            return result
        }

        func add(_ candidate: [GeoPoint], kind: CandidateKind, simplified: Bool = true) {
            // Mindestens drei echte Eckpunkte und drei Segmente. Dadurch
            // wird ein dreipunktiger Hin- und Rückweg nicht als Runde
            // durchgehen, auch wenn das grobe Raster ihn nicht erkennt.
            guard candidate.count >= 4, Set(candidate).count >= 3 else { return }
            guard RouteSimplifier.containsOnlyOriginalEdges(raw, candidate) else { return }
            // Offen und geschlossen können dieselbe Polyline haben (insbesondere
            // bei einer bereits geschlossenen Rohroute). Beide Kind-Angaben sind
            // für die Auswertung relevant und dürfen sich nicht gegenseitig
            // unterdrücken.
            if let existing = result.firstIndex(where: {
                $0.polyline == candidate && $0.kind == kind
            }) {
                // Ein unveränderter Kandidat hat Vorrang vor der Kennzeichnung
                // als bereinigt, falls derselbe Geometrie auf zwei Wegen entsteht.
                if !simplified {
                    result[existing] = Candidate(
                        polyline: candidate,
                        kind: kind,
                        simplified: false
                    )
                }
            } else {
                result.append(Candidate(
                    polyline: candidate,
                    kind: kind,
                    simplified: simplified
                ))
            }
        }

        // Offene Route: Endpunkt und Startpunkt werden ausdrücklich
        // erhalten. Das ist der normale Fall für einen erlaubten Endabstand.
        let opened = eraseExactLoops(raw)
        add(opened, kind: .open, simplified: opened != raw)

        var returns: [Int] = []
        for end in 1..<raw.count where haversineMeters(raw[0], raw[end]) <= tolerance {
            returns.append(end)
        }

        for (returnPosition, end) in returns.enumerated() {
            // Die unveränderte Route bis zu diesem Rückkehrpunkt bleibt ein
            // eigener Kandidat. Auch wenn eine aggressive Löschung ihn zu einer
            // winzigen Schleife verkleinern würde, geht die lange Geometrie nicht
            // in der Diagnose oder Auswahl verloren.
            add(Array(raw[...end]), kind: .closed, simplified: false)

            let interior = Array(raw[..<end])
            guard interior.count >= 3 else { continue }
            let erased = eraseExactLoops(interior)
            guard let last = erased.last, last == interior.last else { continue }
            var candidate = erased
            candidate.append(raw[end])
            add(deduplicated(candidate), kind: .closed)

            // Nach einem exakten früheren Start-Rückkehrpunkt kann die weitere
            // Schleife eigenständig einfach sein. Sie wird separat betrachtet,
            // statt sie in die bereits wiederholte Gesamtroute zu schieben.
            if returnPosition > 0 {
                let segmentStart = returns[returnPosition - 1]
                if raw[segmentStart] == raw[0] {
                    let segment = Array(raw[segmentStart...end])
                    add(segment, kind: .closed, simplified: false)
                    let segmentInterior = Array(segment.dropLast())
                    guard segmentInterior.count >= 3 else { continue }
                    let segmentErased = eraseExactLoops(segmentInterior)
                    guard let segmentLast = segmentErased.last,
                          segmentLast == segmentInterior.last else { continue }
                    var segmentCandidate = segmentErased
                    segmentCandidate.append(segment.last!)
                    add(deduplicated(segmentCandidate), kind: .closed)
                }
            }
        }
        return result
    }
}
