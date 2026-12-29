import Foundation

/// Erzeugt Strecken mit Zieldistanz. Für „Echte Runde“ wird der Startpunkt
/// auf dem Rundkurs selbst platziert (nicht im Zentrum mit Hin- und
/// Rückweg). Mehrere Formen und Richtungen werden parallel gesucht; nur
/// Kandidaten ohne wiederholte Straße, ohne Kehrtwendung und mit
/// erlaubtem Endabstand werden zurückgegeben.
struct RouteGenerator: Sendable {
    var provider: RoutingProvider

    private struct LoopShape {
        var intermediateCount: Int
        var endGapFraction: Double
    }

    private struct LoopSearchResult {
        var polyline: [GeoPoint]
        var length: Double
    }

    /// Ein Kandidat für eine Himmelsrichtung. Nil bedeutet: keine echte,
    /// einfache Schleife im sinnvollen Distanzbereich gefunden.
    func generateLoop(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let acceptableError = max(
            request.toleranceMeters * 2,
            min(100, request.targetDistanceMeters * 0.02)
        )

        for shape in loopShapes(for: request) {
            guard let result = await calibrateLoop(
                for: request,
                headingDegrees: headingDegrees,
                shape: shape
            ) else { continue }
            // Erster plausibler, geometrisch gültiger Kandidat: nicht
            // noch weitere Formen durchprobieren. Das halbiert typischer-
            // weise die Zahl der Routing-Aufrufe.
            if abs(result.length - request.targetDistanceMeters) <= acceptableError {
                return result.polyline
            }
        }
        return nil
    }

    /// Kalibriert eine bestimmte Rundform per Bisektion. Ein ungültiger
    /// Kandidat wird niemals als bestes Ergebnis gespeichert.
    private func calibrateLoop(
        for request: RouteRequest,
        headingDegrees: Double,
        shape: LoopShape
    ) async -> LoopSearchResult? {
        let baseRadiusKm = baseRadiusKm(
            for: request,
            intermediateCount: shape.intermediateCount,
            endGapFraction: shape.endGapFraction
        )
        var low = 0.5, high = 1.8
        var best: LoopSearchResult?
        var bestError = Double.greatestFiniteMagnitude

        // Erst der realistische Radius (Faktor 1.0), danach Bisektion.
        // Fünf gezielte Versuche sind für die Distanzkalibrierung genug;
        // die Form-/Richtungsvielfalt kommt aus den parallelen Batches.
        for iteration in 0..<5 {
            let scale = iteration == 0 ? 1.0 : (low + high) / 2
            let waypoints = loopWaypoints(
                start: request.start,
                radiusKm: baseRadiusKm * scale,
                headingDegrees: headingDegrees,
                intermediateCount: shape.intermediateCount,
                endGapMeters: request.loopEndToleranceMeters * shape.endGapFraction
            )
            guard let route = try? await provider.route(through: waypoints) else { break }
            let length = polylineLengthMeters(route)
            let error = abs(length - request.targetDistanceMeters)
            let analysis = LoopAnalyzer.analyze(polyline: route)
            let hasTurnaround = ManeuverExtractor.extract(from: route)
                .contains { $0.kind == .uTurn }
            let valid = analysis.isSimpleLoop
                && !hasTurnaround
                && analysis.startEndGapMeters <= request.effectiveLoopEndToleranceMeters

            if valid {
                if error < bestError {
                    best = LoopSearchResult(polyline: route, length: length)
                    bestError = error
                }
                if error <= request.toleranceMeters {
                    return LoopSearchResult(polyline: route, length: length)
                }
            }

            if length < request.targetDistanceMeters { low = scale } else { high = scale }
            if high - low < 0.01 { break }
        }
        return best
    }

    /// Out-and-back-Kandidat („Einfach, Wende erlaubt“). Hier ist ein
    /// Wiederholen der Straße ausdrücklich erlaubt; die Gesamtlänge wird
    /// per Bisektion auf die Ziel-Distanz kalibriert.
    func generateOutAndBack(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let baseHalfKm = request.targetDistanceMeters / 2 * 1.27 / 1000.0
        var low = 0.5, high = 1.8
        var best: [GeoPoint]?
        var bestError = Double.greatestFiniteMagnitude

        for _ in 0..<7 {
            let scale = (low + high) / 2
            let far = offsetPoint(
                from: request.start,
                headingDegrees: headingDegrees,
                distanceKm: baseHalfKm * scale
            )
            guard let route = try? await provider.route(through: [request.start, far, request.start]) else {
                break
            }
            let length = polylineLengthMeters(route)
            let error = abs(length - request.targetDistanceMeters)
            if error < bestError, error <= max(
                request.toleranceMeters * 2,
                min(100, request.targetDistanceMeters * 0.02)
            ) {
                best = route
                bestError = error
            }
            if error <= request.toleranceMeters { return route }
            if length < request.targetDistanceMeters { low = scale } else { high = scale }
            if high - low < 0.01 { break }
        }
        return best
    }

    /// Mehrere Kandidaten (verschiedene Richtungen). Die erste Runde nutzt
    /// drei parallel laufende Richtungen; weitere Richtungen werden nur
    /// nachgefordert, wenn die Auswahl nicht ausreicht.
    func generateCandidates(for request: RouteRequest, headings: [Double]? = nil) async -> [[GeoPoint]] {
        switch request.routeKind {
        case .loopNoTurnaround:
            let requestedHeadings = headings ?? [0.0, 120, 240]
            var out: [[GeoPoint]] = []
            for chunk in requestedHeadings.chunked(into: 3) {
                out.append(contentsOf: await generateLoopBatch(for: request, headings: chunk))
            }
            return out
        case .simpleOutAndBack:
            var out: [[GeoPoint]] = []
            for heading in headings ?? [30.0, 150, 270] {
                if let route = await generateOutAndBack(for: request, headingDegrees: heading) {
                    out.append(route)
                }
            }
            return out
        }
    }

    /// Drei Richtungen gleichzeitig statt sequenziell. Das ist der wichtigste
    /// Geschwindigkeitsfaktor: Die Routing-Aufrufe laufen parallel, während
    /// die Bisektion pro Richtung nur noch wenige Anfragen benötigt.
    private func generateLoopBatch(for request: RouteRequest, headings: [Double]) async -> [[GeoPoint]] {
        switch headings.count {
        case 0:
            return []
        case 1:
            guard let loop = await generateLoop(for: request, headingDegrees: headings[0]) else { return [] }
            return [loop]
        case 2:
            async let first = generateLoop(for: request, headingDegrees: headings[0])
            async let second = generateLoop(for: request, headingDegrees: headings[1])
            return [await first, await second].compactMap { $0 }
        default:
            async let first = generateLoop(for: request, headingDegrees: headings[0])
            async let second = generateLoop(for: request, headingDegrees: headings[1])
            async let third = generateLoop(for: request, headingDegrees: headings[2])
            return [await first, await second, await third].compactMap { $0 }
        }
    }

    // MARK: - Geometrie

    private func loopShapes(for request: RouteRequest) -> [LoopShape] {
        if request.loopEndToleranceMeters > 0 {
            // Zuerst ein Ende knapp vor dem Start; danach alternative
            // Formen und schließlich die strikt geschlossene Variante.
            return [
                // 85 % des Limits als Routing-Puffer: OSRM snappt den
                // Endpunkt minimal anders als die geometrische Wegpunktposition.
                LoopShape(intermediateCount: 3, endGapFraction: 0.85),
                LoopShape(intermediateCount: 4, endGapFraction: 0.85),
                LoopShape(intermediateCount: 3, endGapFraction: 0)
            ]
        }
        return [
            LoopShape(intermediateCount: 3, endGapFraction: 0),
            LoopShape(intermediateCount: 4, endGapFraction: 0),
            LoopShape(intermediateCount: 5, endGapFraction: 0)
        ]
    }

    /// Radius aus dem Umfang des regelmäßigen Polygons. Dadurch liegt der
    /// erste Routing-Versuch schon nahe an der Ziel-Distanz.
    private func baseRadiusKm(
        for request: RouteRequest,
        intermediateCount: Int,
        endGapFraction: Double
    ) -> Double {
        let vertices = intermediateCount + 1
        let perimeterFactor = 2 * Double(vertices) * sin(.pi / Double(vertices))
        let distance = request.targetDistanceMeters
            + request.loopEndToleranceMeters * endGapFraction
        return max(0.05, distance / perimeterFactor / 1000.0)
    }

    /// Start liegt auf dem Kreis; die weiteren Punkte folgen in Reihenfolge
    /// um den Kreis. Dadurch entsteht kein radialer Hin- und Rückweg.
    private func loopWaypoints(
        start: GeoPoint,
        radiusKm: Double,
        headingDegrees: Double,
        intermediateCount: Int,
        endGapMeters: Double
    ) -> [GeoPoint] {
        let center = offsetPoint(
            from: start,
            headingDegrees: headingDegrees + 180,
            distanceKm: radiusKm
        )
        let vertices = intermediateCount + 1
        var points: [GeoPoint] = [start]
        for index in 1...intermediateCount {
            let bearing = headingDegrees + Double(index) * 360.0 / Double(vertices)
            points.append(offsetPoint(
                from: center,
                headingDegrees: bearing,
                distanceKm: radiusKm
            ))
        }
        if endGapMeters > 0 {
            let radiusMeters = max(1, radiusKm * 1000)
            let gapAngle = min(90, endGapMeters / radiusMeters * 180 / .pi)
            points.append(offsetPoint(
                from: center,
                headingDegrees: headingDegrees + 360 - gapAngle,
                distanceKm: radiusKm
            ))
        } else {
            points.append(start)
        }
        return points
    }

    private func offsetPoint(from start: GeoPoint, headingDegrees: Double,
                             distanceKm: Double, northScale: Double = 1.0) -> GeoPoint {
        let t = headingDegrees * .pi / 180
        let eastKm = distanceKm * cos(t)
        let northKm = distanceKm * northScale * sin(t)
        return GeoPoint(
            latitude: start.latitude + northKm / 111.32,
            longitude: start.longitude + eastKm / (111.32 * cos(start.latitude * .pi / 180))
        )
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        var result: [[Element]] = []
        var index = 0
        while index < count {
            result.append(Array(self[index..<Swift.min(index + size, count)]))
            index += size
        }
        return result
    }
}
