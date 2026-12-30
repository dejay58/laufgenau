import Foundation

/// Erzeugt Strecken mit Zieldistanz. Für „Echte Runde“ wird der Startpunkt
/// auf dem Rundkurs selbst platziert (nicht im Zentrum mit Hin- und
/// Rückweg). Mehrere Formen und Richtungen werden parallel gesucht; nur
/// Kandidaten ohne wiederholte Straße, ohne Kehrtwendung und mit
/// erlaubtem Endabstand werden zurückgegeben.
struct RouteGenerator: Sendable {
    var provider: RoutingProvider
    var diagnostics: RouteDiagnostics? = nil
    /// Valhalla bleibt bei der App der erste Rundkurs-Versuch; OSRM ist ein
    /// gezielter geometrischer Fallback. Tests und andere Provider nutzen
    /// standardmäßig weiterhin nur ihren bisherigen Weg.
    var loopRoutingFlavors: [RoutingFlavor] = [.automatic]

    private func record(
        _ category: DiagnosticCategory,
        _ event: String,
        request: RouteRequest,
        fields: [String: String] = [:]
    ) {
        diagnostics?.record(category, event, fields: fields)
    }

    private func acceptableDistanceError(for request: RouteRequest) -> Double {
        // Die UI und der Generator verwenden exakt denselben harten Korridor.
        // Ein Best-effort-Fallback darf ihn nicht aufweichen.
        request.toleranceMeters
    }

    /// Routing mit einem segmentweisen Fallback. Manche OSRM-Instanzen
    /// lehnen einen Route-Call mit identischem erstem und letztem Wegpunkt ab.
    /// Der Fallback routet dieselben segments einzeln und setzt sie zusammen;
    /// Geometrie- und Höhenfilter bleiben unverändert.
    private func routeWithFallback(
        through waypoints: [GeoPoint],
        request: RouteRequest,
        throughIntermediate: Bool = false,
        flavor: RoutingFlavor = .automatic
    ) async throws -> [GeoPoint] {
        do {
            let route = try await provider.route(
                through: waypoints,
                throughIntermediate: throughIntermediate,
                flavor: flavor
            )
            guard route.count > 1 else { throw RoutingError.noRoute }
            return route
        } catch {
            guard waypoints.count > 2 else { throw error }
            var fields = [
                "waypoint_count": String(waypoints.count),
                "segment_count": String(waypoints.count - 1),
                "flavor": flavor.rawValue
            ]
            fields["error"] = DiagnosticErrorCode.routing(error)
            record(.routing, "routing_segment_fallback", request: request, fields: fields)

            var combined: [GeoPoint] = []
            for index in 0..<(waypoints.count - 1) {
                let segment = try await provider.route(
                    through: [waypoints[index], waypoints[index + 1]],
                    throughIntermediate: throughIntermediate,
                    flavor: flavor
                )
                guard segment.count > 1 else { throw RoutingError.noRoute }
                if combined.isEmpty {
                    combined.append(contentsOf: segment)
                } else {
                    // Den gemeinsamen Endpunkt nur einmal übernehmen.
                    combined.append(contentsOf: segment.dropFirst())
                }
            }
            guard combined.count > 1 else { throw RoutingError.noRoute }
            return combined
        }
    }

    private struct LoopShape {
        var intermediateCount: Int
        var endGapFraction: Double
    }

    private struct LoopSearchResult {
        var polyline: [GeoPoint]
        var length: Double
    }

    private struct LoopEvaluation {
        let polyline: [GeoPoint]
        let length: Double
        let analysis: LoopAnalysis
        let hasTurnaround: Bool
        let rejectionReasons: [String]
        let valid: Bool
        let error: Double
        let candidateKind: String
        let rawPointCount: Int
        let simplified: Bool
    }

    /// Kompakte, koordinatenlose Diagnose aller Kandidaten eines Routing-Laufs.
    /// Die JSON-Liste wird in einem eigenen Log-Eintrag gespeichert, damit der
    /// 800-Einträge-Ringpuffer nicht durch Einzelereignisse überlaufen wird.
    private struct LoopCandidateDiagnostic: Encodable {
        let candidate_index: Int
        let candidate_kind: String
        let simplified: Bool
        let point_count: Int
        let length_m: Double
        let raw_point_count: Int
        let raw_length_m: Double
        let error_m: Double
        let valid: Bool
        let distance_accepted: Bool
        let reasons: [String]
        let turnaround: Bool
        let end_gap_m: Double
        let repeated_edges: Int
        let revisited_cells: Int
        let self_intersections: Int
    }

    /// Ein Kandidat für eine Himmelsrichtung. Nil bedeutet: keine echte,
    /// einfache Schleife im sinnvollen Distanzbereich gefunden.
    func generateLoop(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let acceptableError = acceptableDistanceError(for: request)
        record(.generation, "loop_search_started", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "acceptable_error_m": String(format: "%.2f", acceptableError)
        ])

        var bestFallback: LoopSearchResult?
        var bestFallbackError = Double.greatestFiniteMagnitude
        for shape in loopShapes(for: request) {
            let shapeID = "\(shape.intermediateCount)-\(shape.endGapFraction)"
            record(.generation, "loop_shape_started", request: request, fields: [
                "heading": String(format: "%.1f", headingDegrees),
                "shape": shapeID
            ])
            guard let result = await calibrateLoop(
                for: request,
                headingDegrees: headingDegrees,
                shape: shape
            ) else { continue }
            // Erster plausibler, geometrisch gültiger Kandidat: nicht
            // noch weitere Formen durchprobieren. Das halbiert typischer-
            // weise die Zahl der Routing-Aufrufe.
            let distanceError = abs(result.length - request.targetDistanceMeters)
            if distanceError < bestFallbackError {
                bestFallback = result
                bestFallbackError = distanceError
            }
            let accepted = distanceError <= acceptableError
            record(.distance, "loop_candidate_checked", request: request, fields: [
                "heading": String(format: "%.1f", headingDegrees),
                "shape": shapeID,
                "length_m": String(format: "%.2f", result.length),
                "error_m": String(format: "%.2f", distanceError),
                "accepted": accepted ? "true" : "false"
            ])
            if accepted {
                record(.generation, "loop_search_succeeded", request: request, fields: [
                    "heading": String(format: "%.1f", headingDegrees),
                    "shape": shapeID
                ])
                return result.polyline
            }
        }
        if let bestFallback, bestFallbackError <= acceptableError {
            // Nur ein Kandidat innerhalb des hart gesetzten Korridors darf
            // zurückgegeben werden. Ein 4,28-km-Ergebnis für 5 km ist kein
            // akzeptabler Best-effort-Fallback.
            record(.generation, "loop_search_best_effort", request: request, fields: [
                "heading": String(format: "%.1f", headingDegrees),
                "error_m": String(format: "%.2f", bestFallbackError)
            ])
            return bestFallback.polyline
        }
        record(.generation, "loop_search_failed", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees)
        ])
        return nil
    }

    /// Bewertet die Rohroute und alle daraus ableitbaren, ausschließlich
    /// aus originalen Kanten bestehenden Rundkurs-Kandidaten.
    private func evaluateLoopRoute(
        _ raw: [GeoPoint],
        for request: RouteRequest
    ) -> [LoopEvaluation] {
        var routes: [(polyline: [GeoPoint], kind: String, simplified: Bool)] = [
            (raw, "raw", false)
        ]
        let endpointTolerance = min(35, max(2, request.effectiveLoopEndToleranceMeters))
        for candidate in RouteSimplifier.simplifiedCandidates(
            from: raw,
            endpointToleranceMeters: endpointTolerance
        ) where candidate.polyline != raw {
            routes.append((candidate.polyline, candidate.kind.rawValue, candidate.simplified))
        }

        let rawLength = polylineLengthMeters(raw)
        let evaluations = routes.map { item -> LoopEvaluation in
            let route = item.polyline
            let length = polylineLengthMeters(route)
            let analysis = LoopAnalyzer.analyze(polyline: route)
            let hasTurnaround = ManeuverExtractor.extract(from: route)
                .contains { $0.kind == .uTurn }
            var rejectionReasons: [String] = []
            let enoughGeometry = route.count >= 4 && Set(route).count >= 3
            if !enoughGeometry { rejectionReasons.append("invalid_geometry") }
            if analysis.repeatedEdgeCount > 0 { rejectionReasons.append("repeated_edges") }
            if analysis.revisitedCellCount > 0 { rejectionReasons.append("revisited_cells") }
            if analysis.selfIntersectionCount > 0 { rejectionReasons.append("self_intersection") }
            if hasTurnaround { rejectionReasons.append("turnaround") }
            if analysis.startEndGapMeters > request.effectiveLoopEndToleranceMeters {
                rejectionReasons.append("end_gap")
            }
            if !analysis.isSimpleLoop && rejectionReasons.isEmpty {
                rejectionReasons.append("invalid_geometry")
            }
            let valid = enoughGeometry && analysis.isSimpleLoop && rejectionReasons.isEmpty
            return LoopEvaluation(
                polyline: route,
                length: length,
                analysis: analysis,
                hasTurnaround: hasTurnaround,
                rejectionReasons: rejectionReasons,
                valid: valid,
                error: abs(length - request.targetDistanceMeters),
                candidateKind: item.kind,
                rawPointCount: raw.count,
                simplified: item.simplified
            )
        }

        // Nicht nur der bevorzugte Kandidat wird protokolliert. Die JSON-Liste
        // enthält Rohroute und jede bereinigte Variante mit ihren Kennzahlen,
        // ohne Koordinaten oder andere geografische Daten zu schreiben.
        let payload = evaluations.enumerated().map { index, evaluation in
            LoopCandidateDiagnostic(
                candidate_index: index,
                candidate_kind: evaluation.candidateKind,
                simplified: evaluation.simplified,
                point_count: evaluation.polyline.count,
                length_m: evaluation.length,
                raw_point_count: raw.count,
                raw_length_m: rawLength,
                error_m: evaluation.error,
                valid: evaluation.valid,
                distance_accepted: evaluation.valid
                    && evaluation.error <= request.toleranceMeters,
                reasons: evaluation.rejectionReasons,
                turnaround: evaluation.hasTurnaround,
                end_gap_m: evaluation.analysis.startEndGapMeters,
                repeated_edges: evaluation.analysis.repeatedEdgeCount,
                revisited_cells: evaluation.analysis.revisitedCellCount,
                self_intersections: evaluation.analysis.selfIntersectionCount
            )
        }
        var candidateJSON = "unavailable"
        if let data = try? JSONEncoder().encode(payload),
           let text = String(data: data, encoding: .utf8) {
            candidateJSON = text
        }
        record(.geometry, "geometry_candidate_batch", request: request, fields: [
            "candidate_count": String(evaluations.count),
            "raw_point_count": String(raw.count),
            "raw_length_m": String(format: "%.2f", rawLength),
            "candidates": candidateJSON
        ])
        return evaluations
    }

    /// Bevorzugt einen akzeptablen Kandidaten. Falls keiner im Distanzkorridor
    /// liegt, bleibt eine gültige Rohroute vor einer stark verkürzten Schleife
    /// erhalten; nur so kann die Kalibrierung deren tatsächliche Länge verwenden.
    private func preferredValidLoopEvaluation(
        _ evaluations: [LoopEvaluation],
        acceptableError: Double
    ) -> LoopEvaluation? {
        let valid = evaluations.filter { $0.valid }
        if let accepted = valid.filter({ $0.error <= acceptableError })
            .min(by: { $0.error < $1.error }) {
            return accepted
        }
        if let raw = valid.first(where: { $0.candidateKind == "raw" }) {
            return raw
        }
        return valid.min { $0.error < $1.error }
    }

    /// Für die Diagnose wird zuerst ein akzeptabler Kandidat mit dem kleinsten
    /// Distanzfehler bevorzugt. Ohne akzeptablen Kandidaten bleibt eine gültige
    /// Rohroute vor einer verkürzten Variante erhalten; ungültige Kandidaten
    /// werden nach der Zahl ihrer Ablehnungsgründe sortiert.
    private func preferredLoopEvaluation(
        _ evaluations: [LoopEvaluation],
        acceptableError: Double
    ) -> LoopEvaluation? {
        if let valid = preferredValidLoopEvaluation(
            evaluations,
            acceptableError: acceptableError
        ) {
            return valid
        }
        return evaluations.min { a, b in
            if a.rejectionReasons.count != b.rejectionReasons.count {
                return a.rejectionReasons.count < b.rejectionReasons.count
            }
            return a.error < b.error
        }
    }

    private func bestValidLoopEvaluation(
        _ evaluations: [LoopEvaluation],
        acceptableError: Double
    ) -> LoopEvaluation? {
        preferredValidLoopEvaluation(evaluations, acceptableError: acceptableError)
    }

    /// Kalibriert eine bestimmte Rundform über mehrere Skalen. Ein ungültiger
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
        let acceptableError = acceptableDistanceError(for: request)
        let shapeID = "\(shape.intermediateCount)-\(shape.endGapFraction)"
        var best: LoopSearchResult?
        var bestError = Double.greatestFiniteMagnitude
        var bestScale = 0.0
        var bestLength = 0.0
        var attempts = 0
        var routingFailures = 0
        var geometryRejections = 0
        var distanceRejections = 0

        // Das Straßennetz ist nicht monoton. Die feste Folge deckt verschiedene
        // Wegnetz-Fenster ab; ein gültiger, aber zu langer/kurzer Kandidat kann
        // zusätzlich eine distanzproportionale Verfeinerung anlegen.
        var scales = [1.0, 0.75, 0.65, 0.70, 0.85, 0.60, 0.55, 0.90, 1.15, 0.50, 1.30, 0.40]
        let flavors = loopRoutingFlavors.isEmpty ? [.automatic] : loopRoutingFlavors
        var scaleIndex = 0
        while scaleIndex < scales.count, attempts < 18 {
            let scale = scales[scaleIndex]
            scaleIndex += 1
            let iteration = attempts
            attempts += 1
            let waypoints = loopWaypoints(
                start: request.start,
                radiusKm: baseRadiusKm * scale,
                headingDegrees: headingDegrees,
                intermediateCount: shape.intermediateCount,
                endGapMeters: request.loopEndToleranceMeters * shape.endGapFraction
            )
            var scaleHadRoute = false

            for flavor in flavors {
                record(.routing, "routing_attempt", request: request, fields: [
                    "heading": String(format: "%.1f", headingDegrees),
                    "shape": shapeID,
                    "iteration": String(iteration),
                    "scale": String(format: "%.4f", scale),
                    "waypoint_count": String(waypoints.count),
                    "intermediate_type": (flavor == .osrm || flavor == .osrmContinueStraight) ? "osrm" : "through",
                    "flavor": flavor.rawValue
                ])
                do {
                    let rawRoute = try await routeWithFallback(
                        through: waypoints,
                        request: request,
                        throughIntermediate: true,
                        flavor: flavor
                    )
                    scaleHadRoute = true
                    let evaluations = evaluateLoopRoute(rawRoute, for: request)
                    guard let displayed = preferredLoopEvaluation(
                        evaluations,
                        acceptableError: acceptableError
                    ) else { continue }
                    let rawLength = polylineLengthMeters(rawRoute)
                    record(.routing, "routing_succeeded", request: request, fields: [
                        "heading": String(format: "%.1f", headingDegrees),
                        "shape": shapeID,
                        "iteration": String(iteration),
                        "flavor": flavor.rawValue,
                        "point_count": String(rawRoute.count),
                        "length_m": String(format: "%.2f", rawLength),
                        "candidate_count": String(evaluations.count)
                    ])
                    if displayed.simplified {
                        record(.geometry, "route_simplified", request: request, fields: [
                            "heading": String(format: "%.1f", headingDegrees),
                            "shape": shapeID,
                            "iteration": String(iteration),
                            "flavor": flavor.rawValue,
                            "raw_point_count": String(rawRoute.count),
                            "selected_point_count": String(displayed.polyline.count),
                            "removed_points": String(max(0, rawRoute.count - displayed.polyline.count)),
                            "candidate_kind": displayed.candidateKind
                        ])
                    }
                    let geometryFields: [String: String] = [
                        "heading": String(format: "%.1f", headingDegrees),
                        "shape": shapeID,
                        "iteration": String(iteration),
                        "flavor": flavor.rawValue,
                        "candidate_kind": displayed.candidateKind,
                        "simplified": displayed.simplified ? "true" : "false",
                        "point_count": String(displayed.polyline.count),
                        "length_m": String(format: "%.2f", displayed.length),
                        "raw_length_m": String(format: "%.2f", rawLength),
                        "repeated_edges": String(displayed.analysis.repeatedEdgeCount),
                        "revisited_cells": String(displayed.analysis.revisitedCellCount),
                        "self_intersections": String(displayed.analysis.selfIntersectionCount),
                        "turnaround": displayed.hasTurnaround ? "true" : "false",
                        "end_gap_m": String(format: "%.2f", displayed.analysis.startEndGapMeters),
                        "end_gap_limit_m": String(format: "%.2f", request.effectiveLoopEndToleranceMeters),
                        "reasons": displayed.rejectionReasons.isEmpty ? "none" : displayed.rejectionReasons.joined(separator: "|")
                    ]
                    record(.geometry, "geometry_check", request: request, fields: geometryFields)
                    if !displayed.valid {
                        geometryRejections += 1
                        record(.geometry, "geometry_rejected", request: request, fields: geometryFields)
                    }
                    if let validBest = bestValidLoopEvaluation(
                        evaluations,
                        acceptableError: acceptableError
                    ) {
                        if validBest.error < bestError {
                            best = LoopSearchResult(polyline: validBest.polyline, length: validBest.length)
                            bestError = validBest.error
                            bestScale = scale
                            bestLength = validBest.length
                        }
                        if validBest.error <= acceptableError {
                            record(.distance, "distance_accepted", request: request, fields: [
                                "heading": String(format: "%.1f", headingDegrees),
                                "shape": shapeID,
                                "iteration": String(iteration),
                                "flavor": flavor.rawValue,
                                "candidate_kind": validBest.candidateKind,
                                "length_m": String(format: "%.2f", validBest.length),
                                "error_m": String(format: "%.2f", validBest.error)
                            ])
                            return LoopSearchResult(polyline: validBest.polyline, length: validBest.length)
                        }
                    }
                    if displayed.error > acceptableError {
                        distanceRejections += 1
                        record(.distance, "distance_rejected", request: request, fields: [
                            "heading": String(format: "%.1f", headingDegrees),
                            "shape": shapeID,
                            "iteration": String(iteration),
                            "flavor": flavor.rawValue,
                            "candidate_kind": displayed.candidateKind,
                            "length_m": String(format: "%.2f", displayed.length),
                            "target_m": String(format: "%.2f", request.targetDistanceMeters),
                            "error_m": String(format: "%.2f", displayed.error),
                            "acceptable_error_m": String(format: "%.2f", acceptableError),
                            "tolerance_m": String(format: "%.2f", request.toleranceMeters)
                        ])
                    }
                } catch {
                    record(.routing, "routing_failed", request: request, fields: [
                        "heading": String(format: "%.1f", headingDegrees),
                        "shape": shapeID,
                        "iteration": String(iteration),
                        "flavor": flavor.rawValue,
                        "error": DiagnosticErrorCode.routing(error)
                    ])
                }
            }

            if !scaleHadRoute {
                routingFailures += 1
                break
            }
            if let best = best, bestError > acceptableError, bestLength > 0 {
                let suggested = bestScale * request.targetDistanceMeters / bestLength
                if suggested >= 0.35, suggested <= 1.50,
                   !scales.contains(where: { abs($0 - suggested) < 0.015 }),
                   scales.count < 18 {
                    scales.append(suggested)
                    record(.generation, "loop_scale_refinement_scheduled", request: request, fields: [
                        "heading": String(format: "%.1f", headingDegrees),
                        "shape": shapeID,
                        "from_scale": String(format: "%.4f", bestScale),
                        "suggested_scale": String(format: "%.4f", suggested)
                    ])
                }
            }
        }
        record(.generation, "calibration_finished", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "shape": shapeID,
            "attempts": String(attempts),
            "routing_failures": String(routingFailures),
            "geometry_rejections": String(geometryRejections),
            "distance_rejections": String(distanceRejections),
            "best_error_m": bestError == Double.greatestFiniteMagnitude
                ? "none" : String(format: "%.2f", bestError),
            "best_scale": best == nil ? "none" : String(format: "%.4f", bestScale)
        ])
        return best
    }

    /// Out-and-back-Kandidat („Einfach, Wende erlaubt“). Wiederholen der
    /// Straße ist ausdrücklich erlaubt. Zu lange Routen werden symmetrisch
    /// auf der bereits gerouteten Geometrie gekürzt; zu kurze Routen werden
    /// mit mehr Bisektionsschritten weiter kalibriert.
    func generateOutAndBack(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let baseHalfKm = request.targetDistanceMeters / 2 * 1.27 / 1000.0
        let allowedError = acceptableDistanceError(for: request)
        var low = 0.5, high = 2.5
        var best: [GeoPoint]?
        var bestError = Double.greatestFiniteMagnitude
        record(.generation, "out_and_back_started", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees)
        ])

        for iteration in 0..<12 {
            let scale = iteration == 0 ? 1.0 : (low + high) / 2
            let far = offsetPoint(
                from: request.start,
                headingDegrees: headingDegrees,
                distanceKm: baseHalfKm * scale
            )
            let waypoints = [request.start, far, request.start]
            record(.routing, "routing_attempt", request: request, fields: [
                "mode": "out_and_back",
                "heading": String(format: "%.1f", headingDegrees),
                "iteration": String(iteration),
                "scale": String(format: "%.4f", scale),
                "waypoint_count": String(waypoints.count)
            ])
            let route: [GeoPoint]
            do {
                route = try await routeWithFallback(through: waypoints, request: request)
            } catch {
                record(.routing, "routing_failed", request: request, fields: [
                    "mode": "out_and_back",
                    "heading": String(format: "%.1f", headingDegrees),
                    "iteration": String(iteration),
                    "error": DiagnosticErrorCode.routing(error)
                ])
                break
            }
            let originalLength = polylineLengthMeters(route)
            var candidate = route
            // Ein zu langer Out-and-back-Verlauf kann ohne neue Route auf
            // genau die halbe Distanz hin und denselben Weg zurück gekürzt
            // werden. Start und Ende bleiben dadurch identisch.
            if originalLength > request.targetDistanceMeters + allowedError,
               let trimmed = trimOutAndBack(route, to: request.targetDistanceMeters) {
                candidate = trimmed
            }
            let length = polylineLengthMeters(candidate)
            let error = abs(length - request.targetDistanceMeters)
            record(.distance, "distance_check", request: request, fields: [
                "mode": "out_and_back",
                "heading": String(format: "%.1f", headingDegrees),
                "iteration": String(iteration),
                "length_m": String(format: "%.2f", length),
                "original_length_m": String(format: "%.2f", originalLength),
                "target_m": String(format: "%.2f", request.targetDistanceMeters),
                "error_m": String(format: "%.2f", error),
                "acceptable_error_m": String(format: "%.2f", allowedError)
            ])
            if error < bestError {
                best = candidate
                bestError = error
            }
            if error <= allowedError {
                record(.generation, "out_and_back_succeeded", request: request, fields: [
                    "heading": String(format: "%.1f", headingDegrees),
                    "length_m": String(format: "%.2f", length)
                ])
                return candidate
            }
            if originalLength < request.targetDistanceMeters { low = scale } else { high = scale }
            if high - low < 0.002 { break }
        }
        record(.generation, "out_and_back_finished", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "accepted": bestError <= allowedError ? "true" : "false",
            "best_error_m": bestError == Double.greatestFiniteMagnitude
                ? "none" : String(format: "%.2f", bestError)
        ])
        return bestError <= allowedError ? best : nil
    }

    /// Schneidet einen gerouteten Out-and-back-Verlauf symmetrisch auf die
    /// gewünschte Gesamtlänge. Es werden ausschließlich vorhandene
    /// Routing-Punkte und interpolierte Punkte auf denselben Segmenten genutzt.
    private func trimOutAndBack(_ route: [GeoPoint], to targetMeters: Double) -> [GeoPoint]? {
        guard route.count >= 3, targetMeters > 0 else { return nil }
        let total = polylineLengthMeters(route)
        guard total > targetMeters else { return nil }
        let half = targetMeters / 2
        var prefix: [GeoPoint] = [route[0]]
        var accumulated = 0.0

        for index in 1..<route.count {
            let a = route[index - 1], b = route[index]
            let segment = haversineMeters(a, b)
            guard segment > 0 else { continue }
            if accumulated + segment <= half {
                prefix.append(b)
                accumulated += segment
                if accumulated >= half { break }
            } else {
                let fraction = (half - accumulated) / segment
                let point = GeoPoint(
                    latitude: a.latitude + (b.latitude - a.latitude) * fraction,
                    longitude: a.longitude + (b.longitude - a.longitude) * fraction
                )
                if point != prefix.last { prefix.append(point) }
                break
            }
        }
        guard prefix.count >= 2 else { return nil }
        var result = prefix
        // Den Umkehrpunkt nur einmal aufnehmen, dann den Weg zurücklaufen.
        for point in prefix.dropLast().reversed() {
            result.append(point)
        }
        return result
    }

    /// Mehrere Kandidaten (verschiedene Richtungen). Die erste Runde nutzt
    /// drei parallel laufende Richtungen; weitere Richtungen werden nur
    /// nachgefordert, wenn die Auswahl nicht ausreicht.
    func generateCandidates(for request: RouteRequest, headings: [Double]? = nil) async -> [[GeoPoint]] {
        let requestedHeadings = headings ?? (request.routeKind == .loopNoTurnaround
            ? [0.0, 120, 240] : [30.0, 150, 270])
        record(.generation, "candidate_batch_started", request: request, fields: [
            "route_kind": request.routeKind.rawValue,
            "headings": String(requestedHeadings.count)
        ])
        var out: [[GeoPoint]] = []
        switch request.routeKind {
        case .loopNoTurnaround:
            for chunk in requestedHeadings.chunked(into: 3) {
                out.append(contentsOf: await generateLoopBatch(for: request, headings: chunk))
            }
        case .simpleOutAndBack:
            for heading in requestedHeadings {
                if let route = await generateOutAndBack(for: request, headingDegrees: heading) {
                    out.append(route)
                }
            }
        }
        record(.generation, "candidate_batch_finished", request: request, fields: [
            "route_kind": request.routeKind.rawValue,
            "candidates": String(out.count)
        ])
        return out
    }

    /// Drei Richtungen gleichzeitig statt sequenziell. Das ist der wichtigste
    /// Geschwindigkeitsfaktor: Die Routing-Aufrufe laufen parallel, während
    /// die gemischte Skalensuche pro Richtung arbeitet.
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
            // Mehrere Seiten vermeiden scharfe, selbstkreuzende Straßenschleifen.
            // Zuerst ein Ende knapp vor dem Start, danach alternative Formen
            // und schließlich die strikt geschlossene Variante.
            return [
                // 85 % des Limits als Routing-Puffer: OSRM snappt den
                // Endpunkt minimal anders als die geometrische Wegpunktposition.
                LoopShape(intermediateCount: 5, endGapFraction: 0.85),
                LoopShape(intermediateCount: 6, endGapFraction: 0.85),
                LoopShape(intermediateCount: 4, endGapFraction: 0.85),
                LoopShape(intermediateCount: 3, endGapFraction: 0.85),
                LoopShape(intermediateCount: 5, endGapFraction: 0),
                LoopShape(intermediateCount: 6, endGapFraction: 0),
                LoopShape(intermediateCount: 3, endGapFraction: 0)
            ]
        }
        return [
            LoopShape(intermediateCount: 5, endGapFraction: 0),
            LoopShape(intermediateCount: 6, endGapFraction: 0),
            LoopShape(intermediateCount: 4, endGapFraction: 0),
            LoopShape(intermediateCount: 3, endGapFraction: 0)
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
