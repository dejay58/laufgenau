import Foundation

/// Erzeugt Rundkurse mit Zieldistanz (PLAN.md §4, M0-Prototyp-validiert).
/// Ellipsen-Wegpunkte um den Start, Bisektion auf geroutete Länge.
/// Zusatz aus dem Prototyp: Best-so-far festhalten (Bisektion kann bei
/// Wegenetz-Wechseln springen — docs/PROTOTYP_M0.md Erkenntnis #2).
struct RouteGenerator {
    var provider: RoutingProvider

    /// Ein Kandidat für eine Himmelsrichtung. nil nur bei Routing-Fehler.
    func generateLoop(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let baseRadiusKm = request.targetDistanceMeters / (2 * .pi) * 1.27 / 1000.0
        var low = 0.5, high = 1.8
        var best: [GeoPoint]? = nil
        var bestError = Double.greatestFiniteMagnitude

        for _ in 0..<10 {
            let scale = (low + high) / 2
            let waypoints = intermediateWaypoints(
                start: request.start,
                radiusKm: baseRadiusKm * scale,
                headingDegrees: headingDegrees,
                count: 3
            ) + [request.start]
            guard let loop = try? await provider.route(through: waypoints) else { return best }

            let length = polylineLengthMeters(loop)
            let error = abs(length - request.targetDistanceMeters)
            if error < bestError { bestError = error; best = loop }
            if error <= request.toleranceMeters { return loop }
            if length < request.targetDistanceMeters { low = scale } else { high = scale }
        }
        return best
    }

    /// Out-and-back-Kandidat ("Einfach, Wende erlaubt"): Start → ferner
    /// Punkt → zurück zum Start. Die Gesamtlänge wird per Bisektion auf
    /// die Ziel-Distanz kalibriert (Hinweg ≈ Rückweg ≈ Ziel/2).
    func generateOutAndBack(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let baseHalfKm = request.targetDistanceMeters / 2 * 1.27 / 1000.0
        var low = 0.5, high = 1.8
        var best: [GeoPoint]? = nil
        var bestError = Double.greatestFiniteMagnitude

        for _ in 0..<10 {
            let scale = (low + high) / 2
            let far = offsetPoint(from: request.start, headingDegrees: headingDegrees,
                                  distanceKm: baseHalfKm * scale)
            guard let route = try? await provider.route(through: [request.start, far, request.start]) else { return best }

            let length = polylineLengthMeters(route)
            let error = abs(length - request.targetDistanceMeters)
            if error < bestError { bestError = error; best = route }
            if error <= request.toleranceMeters { return route }
            if length < request.targetDistanceMeters { low = scale } else { high = scale }
        }
        return best
    }

    /// Mehrere Kandidaten (verschiedene Richtungen) — Auswahl trifft der Scorer.
    /// Echte Runde: 6 Heading-Rundkurse (der Scorer sortiert Wendepunkt-
    /// Strecken ans Ende). Einfach: 3 Out-and-back-Varianten.
    func generateCandidates(for request: RouteRequest) async -> [[GeoPoint]] {
        var out: [[GeoPoint]] = []
        switch request.routeKind {
        case .loopNoTurnaround:
            for heading in [0.0, 60, 120, 180, 240, 300] {
                if let loop = await generateLoop(for: request, headingDegrees: heading) {
                    out.append(loop)
                }
            }
        case .simpleOutAndBack:
            for heading in [30.0, 150, 270] {
                if let route = await generateOutAndBack(for: request, headingDegrees: heading) {
                    out.append(route)
                }
            }
        }
        return out
    }

    // MARK: - Geometrie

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

    private func intermediateWaypoints(start: GeoPoint, radiusKm: Double,
                                       headingDegrees: Double, count: Int) -> [GeoPoint] {
        (1...count).map { i in
            offsetPoint(
                from: start,
                headingDegrees: headingDegrees + Double(i) * 360.0 / Double(count + 1),
                distanceKm: radiusKm,
                northScale: 0.8
            )
        }
        .sorted { bearingDegrees(from: start, to: $0) < bearingDegrees(from: start, to: $1) }
    }
}
