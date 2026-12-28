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

    /// Mehrere Kandidaten (verschiedene Richtungen) — Auswahl trifft der Scorer.
    func generateCandidates(for request: RouteRequest, headings: [Double] = [30, 150, 270]) async -> [[GeoPoint]] {
        var out: [[GeoPoint]] = []
        for heading in headings {
            if let loop = await generateLoop(for: request, headingDegrees: heading) {
                out.append(loop)
            }
        }
        return out
    }

    // MARK: - Geometrie

    private func intermediateWaypoints(start: GeoPoint, radiusKm: Double,
                                       headingDegrees: Double, count: Int) -> [GeoPoint] {
        (1...count).map { i in
            let t = (headingDegrees + Double(i) * 360.0 / Double(count + 1)) * .pi / 180
            let eastKm = radiusKm * cos(t)
            let northKm = radiusKm * 0.8 * sin(t)
            return GeoPoint(
                latitude: start.latitude + northKm / 111.32,
                longitude: start.longitude + eastKm / (111.32 * cos(start.latitude * .pi / 180))
            )
        }
        .sorted { bearingDegrees(from: start, to: $0) < bearingDegrees(from: start, to: $1) }
    }
}
