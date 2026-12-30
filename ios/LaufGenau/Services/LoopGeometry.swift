import Foundation

/// Werkzeuge für echte Rundkurse: Resampling, Entfernen von Stichwegen,
/// exaktes Kürzen auf die Zieldistanz und eine ehrliche Qualitätsprüfung.
///
/// Motivation (Diagnose 2026-12-29/30): Die alte Prüfung verwarf praktisch
/// jeden echten Rundkurs, weil
///  * ein 3-m-Raster jeden Kurvenbogen als „wiederholte Zelle“ zählte,
///  * jede Straßenbiegung über 150° als „Wende“ galt und
///  * ein winziger 4-Punkte-Stummel als „gültige Runde“ bevorzugt wurde.
/// Hier wird stattdessen das geprüft, was Läufer wirklich meinen:
/// keine Kreuzung der eigenen Strecke, kein Zurücklaufen auf demselben Weg.
enum LoopGeometry {

    /// Ergebnis einer Rundkurs-Prüfung. Alle Werte sind geometrisch gemessen,
    /// nicht geschätzt.
    struct Quality: Sendable, Equatable {
        var lengthMeters: Double = 0
        var endGapMeters: Double = 0
        var selfIntersections: Int = 0
        var retraces: Int = 0
        var areaSquareMeters: Double = 0
        var hasEnoughGeometry: Bool = false

        /// Untergrenze für die Fläche: relativ zur Streckenlänge, damit die
        /// Prüfung für 2-km- und 42-km-Runden gleichermaßen gilt. Ein reiner
        /// Hin-und-Rückweg hat praktisch keine Fläche und fällt damit heraus.
        var minimumAreaSquareMeters: Double {
            max(500, 0.002 * lengthMeters * lengthMeters)
        }

        /// Echte Runde: keine Selbstkreuzung, kein Rücklauf auf demselben Weg
        /// und eine Fläche, die nicht auf eine Linie zusammenfällt.
        /// Die Start-/Zielzone (`endZoneMeters`) ist dabei ausgenommen — dort
        /// läuft man zwangsläufig wieder über die eigene Straße, weil die Runde
        /// genau dort beginnt und endet.
        var isSimpleLoop: Bool {
            hasEnoughGeometry
                && selfIntersections == 0
                && retraces == 0
                && areaSquareMeters >= minimumAreaSquareMeters
        }

        var rejectionReasons: [String] {
            var reasons: [String] = []
            if !hasEnoughGeometry { reasons.append("invalid_geometry") }
            if selfIntersections > 0 { reasons.append("self_intersection") }
            if retraces > 0 { reasons.append("retrace") }
            if areaSquareMeters < minimumAreaSquareMeters { reasons.append("degenerate") }
            return reasons
        }
    }

    // MARK: - Basis

    static func withoutConsecutiveDuplicates(_ points: [GeoPoint]) -> [GeoPoint] {
        var result: [GeoPoint] = []
        result.reserveCapacity(points.count)
        for point in points where result.last != point {
            result.append(point)
        }
        return result
    }

    /// Lineare Neuabtastung in festem Meterabstand (inkl. Endpunkt).
    static func resample(_ points: [GeoPoint], stepMeters: Double) -> [GeoPoint] {
        guard points.count > 1, stepMeters > 0 else { return points }
        var result: [GeoPoint] = [points[0]]
        var accumulated = 0.0
        var nextAt = stepMeters
        for index in 1..<points.count {
            let a = points[index - 1]
            let b = points[index]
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
        if let last = points.last, result.last != last {
            result.append(last)
        }
        return result
    }

    static func cumulativeDistances(_ points: [GeoPoint]) -> [Double] {
        var result: [Double] = [0]
        result.reserveCapacity(points.count)
        for index in 1..<points.count {
            result.append(result[index - 1] + haversineMeters(points[index - 1], points[index]))
        }
        return result
    }

    // MARK: - Aufräumen

    /// Entfernt Stichwege und kleine Kringel, die zum selben Punkt zurücklaufen.
    ///
    /// Genau das erzeugt ein Routing-Server, wenn ein Ring-Wegpunkt knapp
    /// neben der Straße liegt: Die Route fährt hin und wieder zurück. Solche
    /// Stichwege sind der häufigste Grund für „Kreuzung/Wende“-Meldungen.
    ///
    /// Kriterium: zwei Punkte liegen geografisch sehr nah (< `nearMeters`),
    /// entlang der Route aber weit auseinander; der Abschnitt ist deutlich
    /// länger als der Luftlinienabstand (Verhältnis `ratio`). Die ersten und
    /// letzten `protectEdgeMeters` bleiben unangetastet (Schließen der Runde).
    static func eraseSpurs(
        _ points: [GeoPoint],
        nearMeters: Double = 14,
        ratio: Double = 2.35,
        maxSpurMeters: Double = 900,
        protectEdgeMeters: Double = 60,
        maxPasses: Int = 6
    ) -> [GeoPoint] {
        var working = withoutConsecutiveDuplicates(points)
        guard working.count >= 5 else { return working }
        for _ in 0..<maxPasses {
            let original = working
            let originalCumulative = cumulativeDistances(original)
            let originalTotal = originalCumulative[originalCumulative.count - 1]
            guard originalTotal > 0 else { break }

            // Feine Abtastung nur für die Erkennung — entfernt wird immer auf
            // den ORIGINALEN Stützpunkten, damit keine neuen Koordinaten
            // entstehen und die Karte exakt die geroutete Linie zeigt.
            let resampled = resample(original, stepMeters: 6)
            let count = resampled.count
            guard count > 8 else { break }
            let cumulative = cumulativeDistances(resampled)
            let total = cumulative[count - 1]

            let cell = max(6.0, nearMeters)
            let cosLat = cos(resampled[0].latitude * .pi / 180)
            func cellKey(_ point: GeoPoint) -> (Int64, Int64) {
                (Int64((point.latitude * 111_320 / cell).rounded(.down)),
                 Int64((point.longitude * 111_320 * cosLat / cell).rounded(.down)))
            }
            var buckets: [Int64: [Int]] = [:]
            buckets.reserveCapacity(count)
            for index in 0..<count {
                let (latCell, lonCell) = cellKey(resampled[index])
                buckets[latCell &* 100_003 &+ lonCell, default: []].append(index)
            }

            var removal: (startDistance: Double, endDistance: Double)?
            outer: for i in 0..<count {
                guard cumulative[i] >= protectEdgeMeters else { continue }
                let (latCell, lonCell) = cellKey(resampled[i])
                var candidates: [Int] = []
                for dLat in -1...1 {
                    for dLon in -1...1 {
                        let neighbour = (latCell &+ Int64(dLat)) &* 100_003 &+ (lonCell &+ Int64(dLon))
                        if let list = buckets[neighbour] { candidates.append(contentsOf: list) }
                    }
                }
                for j in candidates.sorted() where j >= i + 4 {
                    guard total - cumulative[j] >= protectEdgeMeters else { break }
                    let direct = haversineMeters(resampled[i], resampled[j])
                    guard direct <= nearMeters else { continue }
                    let along = cumulative[j] - cumulative[i]
                    guard along <= maxSpurMeters else { break }
                    if along >= ratio * direct + 15 {
                        removal = (cumulative[i], cumulative[j])
                        break outer
                    }
                    break
                }
            }
            guard let cut = removal else { break }

            // Auf Originalindizes abbilden.
            var headEnd = 0
            for index in originalCumulative.indices where originalCumulative[index] <= cut.startDistance {
                headEnd = index
            }
            var tailStart = originalCumulative.count - 1
            for index in originalCumulative.indices where originalCumulative[index] >= cut.endDistance {
                tailStart = index
                break
            }
            guard headEnd + 1 < tailStart, tailStart < original.count else { break }
            working = withoutConsecutiveDuplicates(
                Array(original[0...headEnd]) + Array(original[tailStart...])
            )
            guard working.count >= 5 else { break }
        }
        return working
    }

    /// Kürzt die Strecke am Ende exakt auf `targetMeters`.
    /// Es entstehen keine neuen Wege: nur vorhandene Punkte und interpolierte
    /// Punkte auf vorhandenen Segmenten.
    /// Kürzt den Schwanz **abstandsbewusst**: Gesucht ist ein Schnittpunkt,
    /// dessen Länge im Korridor `target ± tolerance` liegt und der dem Start
    /// möglichst nahe kommt.
    ///
    /// Warum das nötig ist (Log 2026-12-30, Build 24): Auf exakt 5000 m zu
    /// kürzen ist nicht dasselbe wie „nah am Start zu enden“. Bei einem
    /// 5468-m-Ring ergab der Schnitt auf 5000 m einen Endabstand von 315 m
    /// (Limits 300 m) — 68 m früher geschnitten wäre die Länge 5000 − 68 m
    /// (noch im ±100-m-Korridor) und der Abstand kleiner gewesen. Genau diese
    /// Freiheit nutzt diese Funktion.
    static func trimTailNearStart(
        _ points: [GeoPoint],
        targetMeters: Double,
        toleranceMeters: Double
    ) -> (polyline: [GeoPoint], length: Double, endGap: Double)? {
        guard points.count >= 3, targetMeters > 0 else { return nil }
        let start = points[0]
        let tolerance = max(0, toleranceMeters)
        let lower = targetMeters - tolerance
        let upper = targetMeters + tolerance
        let cumulative = cumulativeDistances(points)
        guard let total = cumulative.last, total > lower else { return nil }

        var bestIndex: Int?
        var bestGap = Double.infinity
        var bestError = Double.infinity
        for index in 2..<points.count {
            let along = cumulative[index]
            guard along >= lower, along <= upper else { continue }
            let gap = haversineMeters(start, points[index])
            let error = abs(along - targetMeters)
            // Abstand schlägt Genauigkeit: Ein Endpunkt 40 m näher am Start ist
            // mehr wert als 5 m exaktere Länge.
            if gap < bestGap - 1 || (abs(gap - bestGap) <= 1 && error < bestError) {
                bestGap = gap
                bestError = error
                bestIndex = index
            }
        }
        guard let index = bestIndex else { return nil }
        let polyline = Array(points[0...index])
        return (polyline, cumulative[index], haversineMeters(start, points[index]))
    }

    static func trimTail(_ points: [GeoPoint], to targetMeters: Double) -> [GeoPoint] {
        let total = polylineLengthMeters(points)
        guard points.count >= 2, targetMeters > 0, total > targetMeters else { return points }
        var result: [GeoPoint] = [points[0]]
        result.reserveCapacity(points.count)
        var accumulated = 0.0
        for index in 1..<points.count {
            let a = points[index - 1]
            let b = points[index]
            let segment = haversineMeters(a, b)
            if accumulated + segment < targetMeters {
                result.append(b)
                accumulated += segment
                continue
            }
            let needed = targetMeters - accumulated
            let fraction = segment > 0 ? min(1, max(0, needed / segment)) : 0
            result.append(GeoPoint(
                latitude: a.latitude + (b.latitude - a.latitude) * fraction,
                longitude: a.longitude + (b.longitude - a.longitude) * fraction
            ))
            return result
        }
        return result
    }

    // MARK: - Prüfung

    static func areaSquareMeters(_ points: [GeoPoint]) -> Double {
        guard points.count >= 3 else { return 0 }
        let origin = points[0]
        let metersPerDegreeLatitude = 111_320.0
        let metersPerDegreeLongitude = 111_320.0 * cos(origin.latitude * .pi / 180)
        guard abs(metersPerDegreeLongitude) > 0.0001 else { return 0 }
        var coordinates: [(x: Double, y: Double)] = []
        coordinates.reserveCapacity(points.count)
        for point in points {
            coordinates.append((
                (point.longitude - origin.longitude) * metersPerDegreeLongitude,
                (point.latitude - origin.latitude) * metersPerDegreeLatitude
            ))
        }
        var twiceArea = 0.0
        for index in coordinates.indices {
            let a = coordinates[index]
            let b = coordinates[(index + 1) % coordinates.count]
            twiceArea += a.x * b.y - b.x * a.y
        }
        return abs(twiceArea) / 2
    }

    /// Echte Kreuzungen (X) zwischen nicht benachbarten Segmenten.
    /// Rein geometrisch, mit Raumindex statt Raster-Zählung.
    ///
    /// `endZoneMeters` blendet die Start-/Zielzone aus: Eine Runde muss dort
    /// ankommen, wo sie gestartet ist, und kreuzt dabei unvermeidbar den
    /// eigenen Anfang (Log 2026-12-30: genau das verhinderte jede Route).
    static func selfIntersectionCount(
        _ points: [GeoPoint],
        closedToleranceMeters: Double = 25,
        endZoneMeters: Double = 120
    ) -> Int {
        let count = points.count
        guard count >= 5 else { return 0 }
        let origin = points[0]
        let metersPerDegreeLatitude = 111_320.0
        let metersPerDegreeLongitude = 111_320.0 * cos(origin.latitude * .pi / 180)
        guard abs(metersPerDegreeLongitude) > 0.0001 else { return 0 }
        var xy: [(x: Double, y: Double)] = []
        xy.reserveCapacity(count)
        for point in points {
            xy.append((
                (point.longitude - origin.longitude) * metersPerDegreeLongitude,
                (point.latitude - origin.latitude) * metersPerDegreeLatitude
            ))
        }
        let segments = count - 1
        let closed = haversineMeters(points[0], points[count - 1]) <= closedToleranceMeters
        let cumulative = cumulativeDistances(points)
        let total = cumulative[count - 1]
        // Ein Segment wird nur indiziert, wenn es die Start-/Zielzone
        // verlassen kann. Ob der *Kreuzungspunkt* in der Zone liegt, entscheidet
        // danach die genaue Position (sonst würde ein 500 m langes Anfangsstück
        // alle Kreuzungen darauf verschlucken).
        func mayLeaveEndZone(_ index: Int) -> Bool {
            cumulative[index + 1] > endZoneMeters && cumulative[index] < total - endZoneMeters
        }

        /// Position entlang der Strecke (Meter) für einen Punkt auf Segment `i`.
        func alongRoute(_ index: Int, _ t: Double) -> Double {
            cumulative[index] + t * (cumulative[index + 1] - cumulative[index])
        }

        // Raumindex über Segment-Bounding-Boxen (Zelle 60 m).
        let cellSize = 60.0
        var buckets: [Int64: [Int]] = [:]
        func cellKey(_ x: Double, _ y: Double) -> Int64 {
            Int64((x / cellSize).rounded(.down)) &* 100_003
                &+ Int64((y / cellSize).rounded(.down))
        }
        for index in 0..<segments where mayLeaveEndZone(index) {
            let a = xy[index], b = xy[index + 1]
            let minX = min(a.x, b.x), maxX = max(a.x, b.x)
            let minY = min(a.y, b.y), maxY = max(a.y, b.y)
            let x0 = Int((minX / cellSize).rounded(.down))
            let x1 = Int((maxX / cellSize).rounded(.down))
            let y0 = Int((minY / cellSize).rounded(.down))
            let y1 = Int((maxY / cellSize).rounded(.down))
            // Sehr lange Segmente (Brücken, Alleen) nicht über alle Zellen
            // verteilen — sie werden über die Bounding-Box der Gegenseite
            // ohnehin selten geschnitten.
            if (x1 - x0) * (y1 - y0) > 400 { continue }
            for cx in x0...x1 {
                for cy in y0...y1 {
                    buckets[Int64(cx) &* 100_003 &+ Int64(cy), default: []].append(index)
                }
            }
        }

        var seen = Set<Int64>()
        var intersections = 0
        for (_, list) in buckets {
            guard list.count > 1 else { continue }
            for firstIndex in 0..<(list.count - 1) {
                let i = list[firstIndex]
                for secondIndex in (firstIndex + 1)..<list.count {
                    let j = list[secondIndex]
                    if abs(j - i) < 2 { continue }
                    if i == 0 && j == segments - 1 && closed { continue }
                    let pair = Int64(min(i, j)) &* 1_000_003 &+ Int64(max(i, j))
                    if seen.contains(pair) { continue }
                    seen.insert(pair)
                    guard let params = intersectionParameters(
                        xy[i], xy[i + 1], xy[j], xy[j + 1]
                    ) else { continue }
                    // Start-/Zielzone: Kreuzungen dort sind unvermeidbar
                    // (die Runde muss zurück zum Start) und zählen nicht.
                    let first = alongRoute(i, params.first)
                    let second = alongRoute(j, params.second)
                    let nearStartOrEnd = { (position: Double) in
                        position < endZoneMeters || position > total - endZoneMeters
                    }
                    if nearStartOrEnd(first) || nearStartOrEnd(second) { continue }
                    intersections += 1
                }
            }
        }
        return intersections
    }

    /// Schnittpunkt zweier Segmente a→b und c→d mit Parametern t (auf a→b)
    /// und u (auf c→d), falls sie sich echt (nicht nur berührend) schneiden.
    private static func intersectionParameters(
        _ a: (x: Double, y: Double), _ b: (x: Double, y: Double),
        _ c: (x: Double, y: Double), _ d: (x: Double, y: Double)
    ) -> (first: Double, second: Double)? {
        let rX = b.x - a.x, rY = b.y - a.y
        let sX = d.x - c.x, sY = d.y - c.y
        let denominator = rX * sY - rY * sX
        let epsilon = 1e-9
        guard abs(denominator) > epsilon else { return nil }
        let qX = c.x - a.x, qY = c.y - a.y
        let t = (qX * sY - qY * sX) / denominator
        let u = (qX * rY - qY * rX) / denominator
        guard t > epsilon, t < 1 - epsilon, u > epsilon, u < 1 - epsilon else { return nil }
        return (t, u)
    }

    private static func properIntersection(
        _ a: (x: Double, y: Double), _ b: (x: Double, y: Double),
        _ c: (x: Double, y: Double), _ d: (x: Double, y: Double)
    ) -> Bool {
        func cross(_ o: (x: Double, y: Double), _ p: (x: Double, y: Double),
                   _ q: (x: Double, y: Double)) -> Double {
            (p.x - o.x) * (q.y - o.y) - (p.y - o.y) * (q.x - o.x)
        }
        let d1 = cross(c, d, a)
        let d2 = cross(c, d, b)
        let d3 = cross(a, b, c)
        let d4 = cross(a, b, d)
        let epsilon = 1e-7
        let crosses = ((d1 > epsilon && d2 < -epsilon) || (d1 < -epsilon && d2 > epsilon))
            && ((d3 > epsilon && d4 < -epsilon) || (d3 < -epsilon && d4 > epsilon))
        return crosses
    }

    /// Zählt Stellen, an denen die Strecke auf demselben Weg zurückläuft.
    /// Damit ersetzt diese Messung die alte, viel zu empfindliche
    /// „Wende ≥ 150°“-Regel, die schon eine normale Straßenbiegung verwarf.
    static func retraceCount(
        _ points: [GeoPoint],
        alongSeparationMeters: Double = 45,
        geoCloseMeters: Double = 14,
        minOppositeDegrees: Double = 135,
        endZoneMeters: Double = 120
    ) -> Int {
        let resampled = resample(points, stepMeters: 8)
        let count = resampled.count
        guard count > 8 else { return 0 }
        let cumulative = cumulativeDistances(resampled)
        let minGap = Int((alongSeparationMeters / 8).rounded())
        guard minGap >= 1 else { return 0 }

        let cell = max(6.0, geoCloseMeters)
        let cosLat = cos(resampled[0].latitude * .pi / 180)
        func cellKey(_ point: GeoPoint) -> (Int64, Int64) {
            (Int64((point.latitude * 111_320 / cell).rounded(.down)),
             Int64((point.longitude * 111_320 * cosLat / cell).rounded(.down)))
        }
        var buckets: [Int64: [Int]] = [:]
        for index in 0..<count {
            let (latCell, lonCell) = cellKey(resampled[index])
            buckets[latCell &* 100_003 &+ lonCell, default: []].append(index)
        }

        var hits = 0
        var lastHitDistance = -1_000_000.0
        let totalLength = cumulative[count - 1]
        for i in minGap..<(count - minGap) {
            // Start-/Zielzone ausnehmen: Das letzte Stück vor dem Ziel läuft
            // zwangsläufig auf der Straße des Starts zurück.
            if cumulative[i] < endZoneMeters || cumulative[i] > totalLength - endZoneMeters {
                continue
            }
            let bearingHere = bearingDegrees(from: resampled[i - 1], to: resampled[i + 1])
            let (latCell, lonCell) = cellKey(resampled[i])
            var candidates: [Int] = []
            for dLat in -1...1 {
                for dLon in -1...1 {
                    let neighbour = (latCell &+ Int64(dLat)) &* 100_003 &+ (lonCell &+ Int64(dLon))
                    if let list = buckets[neighbour] { candidates.append(contentsOf: list) }
                }
            }
            candidates.sort()
            for j in candidates where j >= i + minGap && j + 1 < count {
                guard cumulative[j] <= totalLength - endZoneMeters else { break }
                guard haversineMeters(resampled[i], resampled[j]) <= geoCloseMeters else { continue }
                let bearingThere = bearingDegrees(from: resampled[j - 1], to: resampled[j + 1])
                let difference = abs(turnAngleDegrees(from: bearingHere, to: bearingThere))
                if difference >= minOppositeDegrees,
                   cumulative[j] - cumulative[i] >= alongSeparationMeters {
                    if cumulative[i] - lastHitDistance > 120 {
                        hits += 1
                        lastHitDistance = cumulative[i]
                    }
                }
                break
            }
        }
        return hits
    }

    /// Vollständige Qualitätsmessung einer Polyline.
    static func quality(
        of points: [GeoPoint],
        closedToleranceMeters: Double = 25,
        endZoneMeters: Double = 120
    ) -> Quality {
        let significant = withoutConsecutiveDuplicates(points)
        guard significant.count >= 3 else {
            return Quality(hasEnoughGeometry: false)
        }
        let resampled = resample(significant, stepMeters: 8)
        let gap = haversineMeters(significant[0], significant[significant.count - 1])
        let area = areaSquareMeters(resampled)
        let intersections = selfIntersectionCount(
            resampled,
            closedToleranceMeters: closedToleranceMeters + endZoneMeters,
            endZoneMeters: endZoneMeters
        )
        let retraces = retraceCount(resampled, endZoneMeters: endZoneMeters)
        // Mindestens vier Punkte und drei verschiedene Koordinaten: ein reiner
        // Hin-und-Rückweg mit zwei Punkten ist keine Runde.
        let enough = significant.count >= 4 && Set(significant).count >= 3
            && polylineLengthMeters(significant) > 200
        return Quality(
            lengthMeters: polylineLengthMeters(significant),
            endGapMeters: gap,
            selfIntersections: intersections,
            retraces: retraces,
            areaSquareMeters: area,
            hasEnoughGeometry: enough
        )
    }
}
