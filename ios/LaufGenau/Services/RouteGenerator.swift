import Foundation

/// Erzeugt Strecken mit Zieldistanz. Für „Echte Runde“ wird der Startpunkt
/// auf dem Rundkurs selbst platziert (nicht im Zentrum mit Hin- und
/// Rückweg). Mehrere Formen und Richtungen werden parallel gesucht; nur
/// Kandidaten ohne wiederholte Straße, ohne Kehrtwendung und mit
/// erlaubtem Endabstand werden zurückgegeben.
struct RouteGenerator: Sendable {
    var provider: RoutingProvider
    var diagnostics: RouteDiagnostics? = nil

    private func record(
        _ category: DiagnosticCategory,
        _ event: String,
        request: RouteRequest,
        fields: [String: String] = [:]
    ) {
        diagnostics?.record(category, event, fields: fields)
    }

    private func acceptableDistanceError(for request: RouteRequest) -> Double {
        max(
            request.toleranceMeters * 2,
            min(100, request.targetDistanceMeters * 0.02)
        )
    }

    /// Routing mit einem segmentweisen Fallback. Manche OSRM-Instanzen
    /// lehnen einen Route-Call mit identischem erstem und letztem Wegpunkt ab.
    /// Der Fallback routet dieselben segments einzeln und setzt sie zusammen;
    /// Geometrie- und Höhenfilter bleiben unverändert.
    private func routeWithFallback(
        through waypoints: [GeoPoint],
        request: RouteRequest
    ) async throws -> [GeoPoint] {
        do {
            let route = try await provider.route(through: waypoints)
            guard route.count > 1 else { throw RoutingError.noRoute }
            return route
        } catch {
            guard waypoints.count > 2 else { throw error }
            var fields = [
                "waypoint_count": String(waypoints.count),
                "segment_count": String(waypoints.count - 1)
            ]
            fields["error"] = DiagnosticErrorCode.routing(error)
            record(.routing, "routing_segment_fallback", request: request, fields: fields)

            var combined: [GeoPoint] = []
            for index in 0..<(waypoints.count - 1) {
                let segment = try await provider.route(
                    through: [waypoints[index], waypoints[index + 1]]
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
        if let bestFallback {
            // Best-so-far bleibt sichtbar, statt bei einer nicht konvergenten
            // Bisektion komplett keine Ausgabe zu erzeugen. Die tatsächliche
            // Distanz wird in der UI weiterhin ausgewiesen und eine Abweichung
            // wird ausdrücklich als Warnung gezeigt.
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
        let acceptableError = acceptableDistanceError(for: request)
        let shapeID = "\(shape.intermediateCount)-\(shape.endGapFraction)"
        var low = 0.5, high = 1.8
        var best: LoopSearchResult?
        var bestError = Double.greatestFiniteMagnitude
        var attempts = 0
        var routingFailures = 0
        var geometryRejections = 0
        var distanceRejections = 0

        // Erst der realistische Radius (Faktor 1.0), danach Bisektion.
        // Acht Versuche decken auch Wegenetz-Wechsel ab; die Form- und
        // Richtungsvielfalt kommt zusätzlich aus den parallelen Batches.
        for iteration in 0..<8 {
            let scale = iteration == 0 ? 1.0 : (low + high) / 2
            let waypoints = loopWaypoints(
                start: request.start,
                radiusKm: baseRadiusKm * scale,
                headingDegrees: headingDegrees,
                intermediateCount: shape.intermediateCount,
                endGapMeters: request.loopEndToleranceMeters * shape.endGapFraction
            )
            attempts += 1
            record(.routing, "routing_attempt", request: request, fields: [
                "heading": String(format: "%.1f", headingDegrees),
                "shape": shapeID,
                "iteration": String(iteration),
                "scale": String(format: "%.4f", scale),
                "waypoint_count": String(waypoints.count)
            ])
            let route: [GeoPoint]
            do {
                route = try await routeWithFallback(through: waypoints, request: request)
            } catch {
                routingFailures += 1
                record(.routing, "routing_failed", request: request, fields: [
                    "heading": String(format: "%.1f", headingDegrees),
                    "shape": shapeID,
                    "iteration": String(iteration),
                    "error": DiagnosticErrorCode.routing(error)
                ])
                break
            }

            let length = polylineLengthMeters(route)
            let error = abs(length - request.targetDistanceMeters)
            let analysis = LoopAnalyzer.analyze(polyline: route)
            let hasTurnaround = ManeuverExtractor.extract(from: route)
                .contains { $0.kind == .uTurn }
            var rejectionReasons: [String] = []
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
            let valid = analysis.isSimpleLoop && rejectionReasons.isEmpty
            let withinAcceptableError = error <= acceptableError

            record(.routing, "routing_succeeded", request: request, fields: [
                "heading": String(format: "%.1f", headingDegrees),
                "shape": shapeID,
                "iteration": String(iteration),
                "point_count": String(route.count),
                "length_m": String(format: "%.2f", length)
            ])
            let geometryFields: [String: String] = [
                "heading": String(format: "%.1f", headingDegrees),
                "shape": shapeID,
                "iteration": String(iteration),
                "repeated_edges": String(analysis.repeatedEdgeCount),
                "revisited_cells": String(analysis.revisitedCellCount),
                "self_intersections": String(analysis.selfIntersectionCount),
                "turnaround": hasTurnaround ? "true" : "false",
                "end_gap_m": String(format: "%.2f", analysis.startEndGapMeters),
                "end_gap_limit_m": String(format: "%.2f", request.effectiveLoopEndToleranceMeters),
                "reasons": rejectionReasons.isEmpty ? "none" : rejectionReasons.joined(separator: "|")
            ]
            record(.geometry, "geometry_check", request: request, fields: geometryFields)
            if !valid {
                geometryRejections += 1
                record(.geometry, "geometry_rejected", request: request, fields: geometryFields)
            }
            if !withinAcceptableError {
                distanceRejections += 1
                record(.distance, "distance_rejected", request: request, fields: [
                    "heading": String(format: "%.1f", headingDegrees),
                    "shape": shapeID,
                    "iteration": String(iteration),
                    "length_m": String(format: "%.2f", length),
                    "target_m": String(format: "%.2f", request.targetDistanceMeters),
                    "error_m": String(format: "%.2f", error),
                    "acceptable_error_m": String(format: "%.2f", acceptableError),
                    "tolerance_m": String(format: "%.2f", request.toleranceMeters)
                ])
            }

            if valid {
                if error < bestError {
                    best = LoopSearchResult(polyline: route, length: length)
                    bestError = error
                }
                if error <= request.toleranceMeters {
                    record(.distance, "distance_accepted", request: request, fields: [
                        "heading": String(format: "%.1f", headingDegrees),
                        "shape": shapeID,
                        "iteration": String(iteration),
                        "length_m": String(format: "%.2f", length),
                        "error_m": String(format: "%.2f", error)
                    ])
                    return LoopSearchResult(polyline: route, length: length)
                }
            }

            if length < request.targetDistanceMeters { low = scale } else { high = scale }
            if high - low < 0.01 { break }
        }
        record(.generation, "calibration_finished", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "shape": shapeID,
            "attempts": String(attempts),
            "routing_failures": String(routingFailures),
            "geometry_rejections": String(geometryRejections),
            "distance_rejections": String(distanceRejections),
            "best_error_m": bestError == Double.greatestFiniteMagnitude
                ? "none" : String(format: "%.2f", bestError)
        ])
        return best
    }

    /// Out-and-back-Kandidat („Einfach, Wende erlaubt“). Hier ist ein
    /// Wiederholen der Straße ausdrücklich erlaubt; die Gesamtlänge wird
    /// per Bisektion auf die Ziel-Distanz kalibriert.
    func generateOutAndBack(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        let baseHalfKm = request.targetDistanceMeters / 2 * 1.27 / 1000.0
        let allowedError = acceptableDistanceError(for: request)
        var low = 0.5, high = 1.8
        var best: [GeoPoint]?
        var bestError = Double.greatestFiniteMagnitude
        record(.generation, "out_and_back_started", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees)
        ])

        for iteration in 0..<8 {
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
            let length = polylineLengthMeters(route)
            let error = abs(length - request.targetDistanceMeters)
            record(.distance, "distance_check", request: request, fields: [
                "mode": "out_and_back",
                "heading": String(format: "%.1f", headingDegrees),
                "iteration": String(iteration),
                "length_m": String(format: "%.2f", length),
                "target_m": String(format: "%.2f", request.targetDistanceMeters),
                "error_m": String(format: "%.2f", error),
                "acceptable_error_m": String(format: "%.2f", allowedError)
            ])
            // Auch ein nicht exakt kalibrierter Kandidat ist besser als keine
            // Ausgabe. Er bleibt durch die Distanzanzeige als Abweichung
            // erkennbar; Höhen- und Rundenfilter werden nicht gelockert.
            if error < bestError {
                best = route
                bestError = error
            }
            if error <= request.toleranceMeters {
                record(.generation, "out_and_back_succeeded", request: request, fields: [
                    "heading": String(format: "%.1f", headingDegrees),
                    "length_m": String(format: "%.2f", length)
                ])
                return route
            }
            if length < request.targetDistanceMeters { low = scale } else { high = scale }
            if high - low < 0.01 { break }
        }
        record(.generation, "out_and_back_finished", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "accepted": best != nil ? "true" : "false",
            "best_error_m": bestError == Double.greatestFiniteMagnitude
                ? "none" : String(format: "%.2f", bestError)
        ])
        return best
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
