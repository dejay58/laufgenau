import Foundation

/// Baut aus einer rohen Polyline eine bewertete RouteCandidate:
/// Distanz, geglättete Höhen-Kennzahlen, Manöverliste und (über
/// TraceAttributeScorer) echte Surface-/Verkehrsanteile aus OSM.
/// Schlägt ein Teile-Service fehl, bleibt der Anteil ehrlich nil.
/// Ranking (PROTOTYP_M0 #3): Budget-Erfüllung (Höhe) VOR Distanzfehler.
struct RouteScorer {
    var provider: RoutingProvider
    var traceScorer = TraceAttributeScorer()

    func score(polyline: [GeoPoint], for request: RouteRequest) async -> RouteCandidate {
        let heights = (try? await provider.elevations(along: polyline)) ?? []
        let stats = ElevationStats.gainAndRange(heights: heights)
        let trace = try? await traceScorer.shares(along: polyline)
        return RouteCandidate(
            polyline: polyline,
            distanceMeters: polylineLengthMeters(polyline),
            elevationGainMeters: stats.gain,
            elevationRangeMeters: stats.range,
            surfaceShares: trace?.surface,
            busyRoadShare: trace?.busy,
            maneuvers: ManeuverExtractor.extract(from: polyline),
            routeKind: request.routeKind
        )
    }

    /// Sortiert Kandidaten: (0) bei "Echte Runde" ohne Wendepunkt,
    /// (1) Höhenbudget eingehalten, (2) Distanzfehler, (3) weniger Anstieg.
    func ranked(_ candidates: [RouteCandidate], for request: RouteRequest) -> [RouteCandidate] {
        candidates.sorted { a, b in
            if request.routeKind == .loopNoTurnaround {
                let aLoop = !a.hasTurnaround, bLoop = !b.hasTurnaround
                if aLoop != bLoop { return aLoop }
            }
            let aOK = a.elevationGainMeters <= request.maxElevationGainMeters
                && a.elevationRangeMeters <= request.maxElevationRangeMeters
            let bOK = b.elevationGainMeters <= request.maxElevationGainMeters
                && b.elevationRangeMeters <= request.maxElevationRangeMeters
            if aOK != bOK { return aOK }
            let aErr = abs(a.distanceMeters - request.targetDistanceMeters)
            let bErr = abs(b.distanceMeters - request.targetDistanceMeters)
            if aErr != bErr { return aErr < bErr }
            return a.elevationGainMeters < b.elevationGainMeters
        }
    }
}
