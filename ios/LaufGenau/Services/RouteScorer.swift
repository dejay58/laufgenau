import Foundation

/// Baut aus einer rohen Polyline eine bewertete RouteCandidate:
/// Distanz, geglättete Höhen-Kennzahlen, Manöverliste und (über
/// TraceAttributeScorer) echte Surface-/Verkehrsanteile aus OSM.
/// Schlägt ein Teile-Service fehl, bleibt der Anteil ehrlich nil.
/// Ranking (PROTOTYP_M0 #3): Budget-Erfüllung (Höhe) VOR Distanzfehler.
struct RouteScorer: Sendable {
    var provider: RoutingProvider
    var traceScorer = TraceAttributeScorer()
    var diagnostics: RouteDiagnostics? = nil

    private func record(
        _ category: DiagnosticCategory,
        _ event: String,
        request: RouteRequest,
        fields: [String: String] = [:]
    ) {
        diagnostics?.record(category, event, fields: fields)
    }

    func score(polyline: [GeoPoint], for request: RouteRequest) async -> RouteCandidate {
        let distance = polylineLengthMeters(polyline)
        record(.scoring, "score_started", request: request, fields: [
            "point_count": String(polyline.count),
            "distance_m": String(format: "%.2f", distance)
        ])
        async let heightsTask = provider.elevations(along: polyline)
        async let traceTask = traceScorer.analyze(along: polyline)

        var heights: [Double] = []
        do {
            heights = try await heightsTask
            record(.elevation, "elevation_received", request: request, fields: [
                "sample_count": String(heights.count)
            ])
        } catch {
            record(.elevation, "elevation_failed", request: request, fields: [
                "error": DiagnosticErrorCode.routing(error)
            ])
        }

        var trace: TraceAttributeScorer.TraceAnalysis?
        do {
            trace = try await traceTask
        } catch {
            record(.scoring, "trace_failed", request: request, fields: [
                "error": DiagnosticErrorCode.routing(error)
            ])
        }

        // -1 bedeutet „Höhen unbekannt“, nicht „flach“. Dadurch kann die
        // Oberfläche das strikte Höhenbudget nicht durch 0 m umgehen.
        let stats = heights.isEmpty
            ? (gain: -1.0, range: -1.0)
            : ElevationStats.gainAndRange(heights: heights)
        let candidate = RouteCandidate(
            polyline: polyline,
            distanceMeters: distance,
            elevationGainMeters: stats.gain,
            elevationRangeMeters: stats.range,
            surfaceShares: trace?.surface,
            busyRoadShare: trace?.hasData == true ? trace?.busy : nil,
            sideRoadShare: trace?.hasData == true ? trace?.sideRoad : nil,
            crossings: trace?.hasData == true ? trace?.crossings : nil,
            maneuvers: ManeuverExtractor.extract(from: polyline),
            routeKind: request.routeKind,
            loopAnalysis: LoopAnalyzer.analyze(polyline: polyline)
        )

        if heights.isEmpty {
            record(.elevation, "elevation_missing", request: request, fields: [
                "reason": "no_height_samples",
                "max_gain_m": String(format: "%.2f", request.maxElevationGainMeters),
                "max_range_m": String(format: "%.2f", request.maxElevationRangeMeters)
            ])
        } else {
            let gainTooHigh = stats.gain > request.maxElevationGainMeters
            let rangeTooHigh = stats.range > request.maxElevationRangeMeters
            let overBudget = gainTooHigh || rangeTooHigh
            record(.elevation, overBudget ? "elevation_budget_rejected" : "elevation_accepted", request: request, fields: [
                "gain_m": String(format: "%.2f", stats.gain),
                "range_m": String(format: "%.2f", stats.range),
                "max_gain_m": String(format: "%.2f", request.maxElevationGainMeters),
                "max_range_m": String(format: "%.2f", request.maxElevationRangeMeters),
                "gain_over_budget": gainTooHigh ? "true" : "false",
                "range_over_budget": rangeTooHigh ? "true" : "false"
            ])
        }
        record(.scoring, "score_finished", request: request, fields: [
            "distance_m": String(format: "%.2f", candidate.distanceMeters),
            "has_elevation_data": candidate.hasElevationData ? "true" : "false",
            "has_turnaround": candidate.hasTurnaround ? "true" : "false",
            "simple_loop": candidate.loopAnalysis.isSimpleLoop ? "true" : "false"
        ])
        return candidate
    }

    /// Sortiert Kandidaten: bei "Echte Runde" zuerst geometrisch gültige
    /// Schleifen, dann harter Distanzkorridor und Höhenbudget. Erst danach
    /// beeinflussen der Verkehrs-Schalter und die Nebenstraßen-Präferenz das
    /// Ranking. Fehlende OSM-Daten werden nicht als null Verkehr gewertet.
    func ranked(_ candidates: [RouteCandidate], for request: RouteRequest) -> [RouteCandidate] {
        candidates.sorted { a, b in
            if request.routeKind == .loopNoTurnaround {
                if a.loopAnalysis.isSimpleLoop != b.loopAnalysis.isSimpleLoop {
                    return a.loopAnalysis.isSimpleLoop
                }
                if a.hasTurnaround != b.hasTurnaround {
                    return !a.hasTurnaround
                }
            }
            let aDistanceOK = a.hasTargetDistance(for: request)
            let bDistanceOK = b.hasTargetDistance(for: request)
            if aDistanceOK != bDistanceOK { return aDistanceOK }
            let aOK = a.hasElevationData
                && a.elevationGainMeters <= request.maxElevationGainMeters
                && a.elevationRangeMeters <= request.maxElevationRangeMeters
            let bOK = b.hasElevationData
                && b.elevationGainMeters <= request.maxElevationGainMeters
                && b.elevationRangeMeters <= request.maxElevationRangeMeters
            if aOK != bOK { return aOK }
            if request.avoidBusyRoads, let aBusy = a.busyRoadShare, let bBusy = b.busyRoadShare,
               aBusy != bBusy {
                return aBusy < bBusy
            }
            if let aSide = a.sideRoadShare, let bSide = b.sideRoadShare, aSide != bSide {
                return aSide > bSide
            }
            let aErr = abs(a.distanceMeters - request.targetDistanceMeters)
            let bErr = abs(b.distanceMeters - request.targetDistanceMeters)
            if aErr != bErr { return aErr < bErr }
            return a.elevationGainMeters < b.elevationGainMeters
        }
    }
}
