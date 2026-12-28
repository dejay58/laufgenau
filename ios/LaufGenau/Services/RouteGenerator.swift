import Foundation

/// Erzeugt Strecken mit Zieldistanz (PLAN.md §4, M0-Prototyp-validiert).
/// Ellipsen-Wegpunkte um den Start, Bisektion auf geroutete Länge.
/// Zusatz aus dem Prototyp: Best-so-far festhalten (Bisektion kann bei
/// Wegenetz-Wechseln springen — docs/PROTOTYP_M0.md Erkenntnis #2).
///
/// Wichtig (Nutzer-Vorgaben): Die Höhen-Vorgabe (Anstieg UND Spannweite)
/// und — bei "Echter Runde" — die Bedingung "keine Straße/Punkt doppelt"
/// (LoopAnalyzer) gehen in die Best-so-far-Bewertung jedes Kandidaten
/// ein. Ein Kandidat wird nur verfrüht akzeptiert, wenn er in der
/// Distanz-Toleranz liegt UND das Höhenbudget einhält UND (bei echter
/// Runde) eine einfache Schleife ist.
struct RouteGenerator {
    var provider: RoutingProvider

    /// Kombinierte Güte eines Kandidaten (kleiner = besser), in
    /// "Distanzfehler-Äquivalent": Distanzfehler + Höhenüberschuss×25
    /// (+500, wenn eine echte Runde keine einfache Schleife ist).
    private func candidateScore(length: Double, gain: Double, range: Double,
                                isSimpleLoop: Bool, for request: RouteRequest) -> Double {
        let distanceError = abs(length - request.targetDistanceMeters)
        let excess = max(0, gain - request.maxElevationGainMeters)
            + max(0, range - request.maxElevationRangeMeters)
        var score = distanceError + excess * 25
        if request.routeKind == .loopNoTurnaround && !isSimpleLoop {
            score += 500
        }
        return score
    }

    /// Höhenprobe nur für Kandidaten nahe der Zieldistanz (spart DEM-Calls):
    /// nil, wenn keine Höhen verfügbar sind.
    private func elevationProbe(for polyline: [GeoPoint]) async -> (gain: Double, range: Double)? {
        guard let heights = try? await provider.elevations(along: polyline), !heights.isEmpty else { return nil }
        return ElevationStats.gainAndRange(heights: heights)
    }

    /// Ein Kandidat für eine Himmelsrichtung. nil nur bei Routing-Fehler.
    func generateLoop(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let baseRadiusKm = request.targetDistanceMeters / (2 * .pi) * 1.27 / 1000.0
        var low = 0.5, high = 1.8
        var best: [GeoPoint]? = nil
        var bestScore = Double.greatestFiniteMagnitude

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
            let isSimple = LoopAnalyzer.analyze(polyline: loop).isSimpleLoop

            var gain = 0.0, range = 0.0, evaluated = false, feasible = true
            if error <= max(request.toleranceMeters * 5, 150) {
                if let probe = await elevationProbe(for: loop) {
                    gain = probe.gain; range = probe.range; evaluated = true
                    feasible = gain <= request.maxElevationGainMeters
                        && range <= request.maxElevationRangeMeters
                }
            }
            let score = candidateScore(length: length, gain: gain, range: range,
                                       isSimpleLoop: isSimple, for: request)
            if score < bestScore { bestScore = score; best = loop }

            // Verfrüht akzeptieren nur, wenn wirklich alles passt:
            // Distanz im Korridor + Höhenbudget ok + einfache Schleife.
            let loopOK = request.routeKind != .loopNoTurnaround || isSimple
            if error <= request.toleranceMeters, loopOK, !evaluated || feasible {
                return loop
            }
            if length < request.targetDistanceMeters { low = scale } else { high = scale }
        }
        return best
    }

    /// Out-and-back-Kandidat ("Einfach, Wende erlaubt"): Start → ferner
    /// Punkt → zurück zum Start. Die Gesamtlänge wird per Bisektion auf
    /// die Ziel-Distanz kalibriert (Hinweg ≈ Rückweg ≈ Ziel/2); das
    /// Höhenbudget geht wie oben in die Best-so-far-Bewertung ein.
    func generateOutAndBack(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let baseHalfKm = request.targetDistanceMeters / 2 * 1.27 / 1000.0
        var low = 0.5, high = 1.8
        var best: [GeoPoint]? = nil
        var bestScore = Double.greatestFiniteMagnitude

        for _ in 0..<10 {
            let scale = (low + high) / 2
            let far = offsetPoint(from: request.start, headingDegrees: headingDegrees,
                                  distanceKm: baseHalfKm * scale)
            guard let route = try? await provider.route(through: [request.start, far, request.start]) else { return best }

            let length = polylineLengthMeters(route)
            let error = abs(length - request.targetDistanceMeters)

            var gain = 0.0, range = 0.0, evaluated = false, feasible = true
            if error <= max(request.toleranceMeters * 5, 150) {
                if let probe = await elevationProbe(for: route) {
                    gain = probe.gain; range = probe.range; evaluated = true
                    feasible = gain <= request.maxElevationGainMeters
                        && range <= request.maxElevationRangeMeters
                }
            }
            let score = candidateScore(length: length, gain: gain, range: range,
                                       isSimpleLoop: true, for: request)
            if score < bestScore { bestScore = score; best = route }

            if error <= request.toleranceMeters, !evaluated || feasible {
                return route
            }
            if length < request.targetDistanceMeters { low = scale } else { high = scale }
        }
        return best
    }

    /// Mehrere Kandidaten (verschiedene Richtungen) — Auswahl trifft der Scorer.
    /// Echte Runde: 6 Heading-Rundkurse. Einfach: 3 Out-and-back-Varianten.
    /// Mit `headings` für die Nacherzeugung weiterer Richtungen, wenn die
    /// erste Runde keine Strecke im Höhenbudget / keine echte Schleife liefert.
    func generateCandidates(for request: RouteRequest, headings: [Double]? = nil) async -> [[GeoPoint]] {
        var out: [[GeoPoint]] = []
        switch request.routeKind {
        case .loopNoTurnaround:
            for heading in headings ?? [0.0, 60, 120, 180, 240, 300] {
                if let loop = await generateLoop(for: request, headingDegrees: heading) {
                    out.append(loop)
                }
            }
        case .simpleOutAndBack:
            for heading in headings ?? [30.0, 150, 270] {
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
