import Foundation

/// Erzeugt Strecken mit Zieldistanz.
///
/// **Echte Runde (neuer Kern, 2026-12-30):** Ein Ring aus Wegpunkten liegt um
/// den Start (der Start selbst liegt auf dem Ring). Der Radius wird iterativ so
/// eingestellt, dass die geroutete Runde etwas länger als die Zieldistanz ist.
/// Anschließend wird der Schwanz exakt auf die Zieldistanz gekürzt — dadurch
/// stimmt die Distanz auf wenige Meter, obwohl das Straßennetz nur diskrete
/// Längen zulässt. Vorher werden Stichwege entfernt (typische Ursache für
/// „Kreuzung“ und „Wende“). Nur geometrisch ehrliche Runden werden zurück-
/// gegeben: keine Selbstkreuzung, kein Zurücklaufen auf demselben Weg.
struct RouteGenerator: Sendable {
    var provider: RoutingProvider
    var diagnostics: RouteDiagnostics? = nil
    /// Reihenfolge der Routing-Dienste für Rundkurse. Der erste Dienst wird
    /// bevorzugt; der zweite nur, wenn der erste keine gültige Runde liefert.
    var loopRoutingFlavors: [RoutingFlavor] = [.automatic]

    /// Harte Obergrenze für Routing-Aufrufe pro Richtung. Drei Richtungen
    /// laufen parallel: Mit OSRM (~0,4 s je Aufruf) bleibt eine Runde damit
    /// unter ~3,5 s, mit Valhalla (~1 s) unter ~7 s.
    private var callsPerHeading: Int { 7 }

    /// Erfahrungswert: Die geroutete Länge liegt typischerweise ~45 % über dem
    /// Umfang des Wegpunkt-Rings. Startet die Suche mit diesem Faktor, ist
    /// schon der erste Aufruf nah an der Zieldistanz (Diagnose 2026-12-30:
    /// ohne Faktor war jeder erste Versuch 1,6–2,5× zu lang).
    private var ringRoutingFactor: Double { 1.45 }

    /// Harte Obergrenze für eine komplette Rundkurs-Suche (alle Richtungen und
    /// Batches). Ohne Deckel konnte eine gedrosselte öffentliche Instanz die
    /// Suche auf über 200 s strecken — inakzeptabel für einen Startvorgang.
    var loopSearchTimeout: TimeInterval = 20

    private func record(
        _ category: DiagnosticCategory,
        _ event: String,
        request: RouteRequest,
        fields: [String: String] = [:]
    ) {
        diagnostics?.record(category, event, fields: fields)
    }

    private func acceptableDistanceError(for request: RouteRequest) -> Double {
        request.toleranceMeters
    }

    // MARK: - Routing mit Segment-Fallback

    /// Routing mit einem segmentweisen Fallback. Manche OSRM-Instanzen
    /// lehnen einen Route-Call mit identischem erstem und letztem Wegpunkt ab.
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
            record(.routing, "routing_segment_fallback", request: request, fields: [
                "waypoint_count": String(waypoints.count),
                "flavor": flavor.rawValue,
                "error": DiagnosticErrorCode.routing(error)
            ])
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
                    combined.append(contentsOf: segment.dropFirst())
                }
            }
            guard combined.count > 1 else { throw RoutingError.noRoute }
            return combined
        }
    }

    // MARK: - Rundkurs-Kandidat

    /// Ein geprüfter Rundkurs-Kandidat mit allen Messwerten.
    private struct LoopCandidate {
        var polyline: [GeoPoint]
        var length: Double
        var quality: LoopGeometry.Quality
        var radiusMeters: Double
        var vertices: Int
        var flavor: RoutingFlavor
        var rawLength: Double
        var trimmedMeters: Double
        var distanceError: Double
        var reasons: [String]
        var isAccepted: Bool
    }

    /// Bewertet eine geroutete Ring-Runde in **zwei Varianten**:
    ///  * `closed` — die Runde so, wie sie geroutet wurde (Ende am Start),
    ///  * `trimmed` — auf die Zieldistanz gekürzt (Ende kurz vor dem Start).
    /// Bei großem erlaubtem Endabstand gewinnt die gekürzte Variante, weil sie
    /// die Distanz exakt trifft. Bei kleinem Endabstand (z. B. 0 m) ist die
    /// ungeschnittene Runde die einzige, die die Regel einhalten kann — sie
    /// wird deshalb gleichberechtigt geprüft.
    private func evaluateLoopVariants(
        raw: [GeoPoint],
        request: RouteRequest,
        radiusMeters: Double,
        vertices: Int,
        flavor: RoutingFlavor
    ) -> [LoopCandidate] {
        let target = request.targetDistanceMeters
        let gapLimit = request.effectiveLoopEndToleranceMeters

        // 1. Stichwege und Mini-Kringel entfernen (Routing-Artefakte).
        let cleaned = LoopGeometry.eraseSpurs(raw)
        let cleanedLength = polylineLengthMeters(cleaned)
        guard cleanedLength > 0 else { return [] }

        func make(_ polyline: [GeoPoint], trimmedMeters: Double) -> LoopCandidate {
            let quality = LoopGeometry.quality(of: polyline)
            let length = polylineLengthMeters(polyline)
            let distanceError = abs(length - target)
            var reasons = quality.rejectionReasons
            if distanceError > acceptableDistanceError(for: request) { reasons.append("distance") }
            if quality.endGapMeters > gapLimit { reasons.append("end_gap") }
            if cleanedLength < target * 0.85 { reasons.append("too_short") }
            return LoopCandidate(
                polyline: polyline,
                length: length,
                quality: quality,
                radiusMeters: radiusMeters,
                vertices: vertices,
                flavor: flavor,
                rawLength: cleanedLength,
                trimmedMeters: trimmedMeters,
                distanceError: distanceError,
                reasons: reasons,
                isAccepted: reasons.isEmpty
            )
        }

        var variants: [LoopCandidate] = [make(cleaned, trimmedMeters: 0)]
        if cleanedLength > target - acceptableDistanceError(for: request) {
            // (a) exakt auf die Zieldistanz kürzen
            if cleanedLength > target {
                let trimmed = LoopGeometry.trimTail(cleaned, to: target)
                variants.append(make(trimmed, trimmedMeters: cleanedLength - polylineLengthMeters(trimmed)))
            }
            // (b) im Toleranzkorridor den startnächsten Schnitt suchen —
            //     das ist der Kandidat, der den Endabstand einhält.
            if let near = LoopGeometry.trimTailNearStart(
                cleaned,
                targetMeters: target,
                toleranceMeters: acceptableDistanceError(for: request) * 0.95
            ) {
                let alreadyPresent = variants.contains { variant in
                    abs(variant.length - near.length) < 1
                        && abs(variant.quality.endGapMeters - near.endGap) < 1
                }
                if !alreadyPresent || near.endGap < gapLimit {
                    variants.append(make(near.polyline, trimmedMeters: cleanedLength - near.length))
                }
            }
        }
        return variants
    }

    /// Sortiert Varianten: akzeptierte zuerst, dort kleinster Distanzfehler.
    private func betterCandidate(_ lhs: LoopCandidate, _ rhs: LoopCandidate) -> Bool {
        if lhs.isAccepted != rhs.isAccepted { return lhs.isAccepted }
        if lhs.isAccepted {
            if lhs.distanceError != rhs.distanceError { return lhs.distanceError < rhs.distanceError }
            return lhs.quality.endGapMeters < rhs.quality.endGapMeters
        }
        if lhs.reasons.count != rhs.reasons.count { return lhs.reasons.count < rhs.reasons.count }
        return lhs.distanceError < rhs.distanceError
    }

    private func logCandidate(
        _ candidate: LoopCandidate,
        request: RouteRequest,
        heading: Double,
        iteration: Int
    ) {
        let accepted = candidate.isAccepted
        record(.geometry, "geometry_check", request: request, fields: [
            "heading": String(format: "%.1f", heading),
            "shape": String(candidate.vertices),
            "iteration": String(iteration),
            "flavor": candidate.flavor.rawValue,
            "point_count": String(candidate.polyline.count),
            "length_m": String(format: "%.2f", candidate.length),
            "raw_length_m": String(format: "%.2f", candidate.rawLength),
            "trimmed_m": String(format: "%.2f", candidate.trimmedMeters),
            "radius_m": String(format: "%.0f", candidate.radiusMeters),
            "self_intersections": String(candidate.quality.selfIntersections),
            "retraces": String(candidate.quality.retraces),
            "area_m2": String(format: "%.0f", candidate.quality.areaSquareMeters),
            "end_gap_m": String(format: "%.2f", candidate.quality.endGapMeters),
            "end_gap_limit_m": String(format: "%.2f", request.effectiveLoopEndToleranceMeters),
            "end_zone_m": "120",
            "error_m": String(format: "%.2f", candidate.distanceError),
            "accepted": accepted ? "true" : "false",
            "reasons": candidate.reasons.isEmpty ? "none" : candidate.reasons.joined(separator: "|")
        ])
        if !accepted {
            record(.geometry, "geometry_rejected", request: request, fields: [
                "reasons": candidate.reasons.joined(separator: "|"),
                "length_m": String(format: "%.2f", candidate.length),
                "error_m": String(format: "%.2f", candidate.distanceError),
                "end_gap_m": String(format: "%.2f", candidate.quality.endGapMeters)
            ])
            if candidate.reasons.contains("distance") && candidate.reasons.count == 1 {
                record(.distance, "distance_rejected", request: request, fields: [
                    "length_m": String(format: "%.2f", candidate.length),
                    "target_m": String(format: "%.2f", request.targetDistanceMeters),
                    "error_m": String(format: "%.2f", candidate.distanceError),
                    "acceptable_error_m": String(format: "%.2f", request.toleranceMeters)
                ])
            }
        }
    }

    // MARK: - Ring-Geometrie

    private struct RingSpec {
        var vertices: Int      // Zwischenpunkte ohne Start
        var calls: Int         // Routing-Budget für diese Form
    }

    /// Ringformen in der Reihenfolge, in der sie versucht werden. Mehr Ecken
    /// ergeben rundere Runden, weniger Ecken passen besser in enge Netze.
    private func ringSpecs(for request: RouteRequest) -> [RingSpec] {
        // Reihenfolge = Erfolgsquote in den Messreihen (Bruck, Wien, Prater).
        // Form 4 ist in kleinen Orten mit Fluss/Bahn oft die einzige, die ohne
        // Kreuzung passt, deshalb bekommt sie ein eigenes Budget.
        [
            RingSpec(vertices: 5, calls: 3),
            RingSpec(vertices: 4, calls: 2),
            RingSpec(vertices: 6, calls: 1),
            RingSpec(vertices: 7, calls: 1)
        ]
    }

    /// Umfang eines regelmäßigen (n+1)-Ecks — Ausgangspunkt für den Radius.
    private func ringPerimeterFactor(vertices: Int) -> Double {
        let corners = Double(vertices + 1)
        return 2 * corners * sin(.pi / corners)
    }

    /// Start liegt auf dem Ring; die weiteren Punkte folgen rundherum.
    /// Dadurch entsteht kein radialer Hin- und Rückweg.
    private func ringWaypoints(
        start: GeoPoint,
        radiusMeters: Double,
        headingDegrees: Double,
        vertices: Int
    ) -> [GeoPoint] {
        let center = offsetPoint(
            from: start,
            headingDegrees: headingDegrees + 180,
            distanceKm: radiusMeters / 1000
        )
        let corners = vertices + 1
        var points: [GeoPoint] = [start]
        points.reserveCapacity(vertices + 2)
        for index in 1...vertices {
            let bearing = headingDegrees + Double(index) * 360.0 / Double(corners)
            points.append(offsetPoint(
                from: center,
                headingDegrees: bearing,
                distanceKm: radiusMeters / 1000
            ))
        }
        points.append(start)
        return points
    }

    // MARK: - Öffentliche Rundkurs-Erzeugung

    /// Ein Kandidat für eine Himmelsrichtung. Nil bedeutet: keine ehrliche
    /// Runde im Distanzkorridor gefunden.
    func generateLoop(for request: RouteRequest, headingDegrees: Double) async -> [GeoPoint]? {
        await generateLoop(for: request,
                           headingDegrees: headingDegrees,
                           deadline: Date().addingTimeInterval(loopSearchTimeout))
    }

    /// Wie oben, aber mit gemeinsamem Zeitbudget über mehrere Richtungen.
    private func generateLoop(for request: RouteRequest, headingDegrees: Double, deadline: Date) async -> [GeoPoint]? {
        let acceptableError = acceptableDistanceError(for: request)
        record(.generation, "loop_search_started", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "acceptable_error_m": String(format: "%.2f", acceptableError),
            "end_gap_limit_m": String(format: "%.2f", request.effectiveLoopEndToleranceMeters)
        ])

        let flavors = loopRoutingFlavors.isEmpty ? [RoutingFlavor.automatic] : loopRoutingFlavors
        let specs = ringSpecs(for: request)
        var usedCalls = 0
        var best: LoopCandidate?

        var attemptIndex = 0
        var flavorBusyFailures = 0
        let searchBegan = Date()
        for (flavorIndex, flavor) in flavors.enumerated() {
            // Jeder Dienst bekommt seinen Anteil am Restbudget. Vorher fraß
            // ein gedrosseltes OSRM die komplette Zeit, und der zuverlässige
            // Valhalla-Fallback kam nie zum Zug.
            let remaining = deadline.timeIntervalSince(searchBegan)
            let share = max(2.0, remaining / Double(max(1, flavors.count - flavorIndex)))
            let flavorDeadline = min(deadline, Date().addingTimeInterval(share))
            // Zähler gilt je Dienst: Erst wenn *dieser* Dienst zweimal nicht
            // antwortet, geht das Budget an den nächsten.
            flavorBusyFailures = 0
            for spec in specs {
                if usedCalls >= callsPerHeading { break }
                if Date() >= flavorDeadline {
                    record(.routing, "loop_search_timeout", request: request, fields: [
                        "heading": String(format: "%.1f", headingDegrees),
                        "flavor": flavor.rawValue,
                        "phase": "budget",
                        "calls": String(usedCalls)
                    ])
                    break
                }
                if flavorBusyFailures >= 2 {
                    // Der Dienst antwortet nicht (429/Netz). Das restliche
                    // Budget gehört dem nächsten Dienst — sonst bleibt am
                    // Ende gar keine Route übrig (Log 2026-12-30: 14 von 44
                    // Aufrufen scheiterten, der letzte Batch komplett).
                    break
                }
                let budget = min(spec.calls, callsPerHeading - usedCalls)
                guard let candidate = await calibrateRing(
                    for: request,
                    headingDegrees: headingDegrees,
                    vertices: spec.vertices,
                    flavor: flavor,
                    budget: budget,
                    startAttempt: attemptIndex,
                    deadline: flavorDeadline
                ) else { continue }
                usedCalls += candidate.callsUsed
                attemptIndex += candidate.callsUsed
                flavorBusyFailures += candidate.busyFailures
                guard let ring = candidate.best else { continue }
                if ring.isAccepted {
                    record(.generation, "loop_search_succeeded", request: request, fields: [
                        "heading": String(format: "%.1f", headingDegrees),
                        "shape": String(ring.vertices),
                        "flavor": ring.flavor.rawValue,
                        "length_m": String(format: "%.2f", ring.length),
                        "trimmed_m": String(format: "%.2f", ring.trimmedMeters),
                        "end_gap_m": String(format: "%.2f", ring.quality.endGapMeters),
                        "calls": String(usedCalls)
                    ])
                    record(.distance, "distance_accepted", request: request, fields: [
                        "length_m": String(format: "%.2f", ring.length),
                        "error_m": String(format: "%.2f", ring.distanceError)
                    ])
                    return ring.polyline
                }
                if best == nil || betterCandidate(ring, best!) {
                    best = ring
                }
            }
            if usedCalls >= callsPerHeading { break }
        }

        // Nur der Endabstand zu groß? Dann ist die Runde trotzdem brauchbar:
        // Der Läufer geht das letzte Stück zu Fuß, statt gar keine Route zu
        // bekommen. Die Distanz und die Geometrie stimmen.
        if let relaxed = best,
           relaxed.reasons.allSatisfy({ $0 == "end_gap" }),
           relaxed.quality.endGapMeters <= request.relaxedLoopEndToleranceMeters {
            record(.generation, "loop_search_relaxed_gap", request: request, fields: [
                "heading": String(format: "%.1f", headingDegrees),
                "length_m": String(format: "%.2f", relaxed.length),
                "end_gap_m": String(format: "%.2f", relaxed.quality.endGapMeters),
                "end_gap_limit_m": String(format: "%.2f", request.effectiveLoopEndToleranceMeters),
                "relaxed_limit_m": String(format: "%.2f", request.relaxedLoopEndToleranceMeters)
            ])
            return relaxed.polyline
        }

        record(.generation, "loop_search_failed", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "calls": String(usedCalls),
            "flavors": String(flavors.count),
            "best_reasons": best.map { $0.reasons.joined(separator: "|") } ?? "none",
            "best_length_m": best.map { String(format: "%.2f", $0.length) } ?? "none",
            "best_gap_m": best.map { String(format: "%.2f", $0.quality.endGapMeters) } ?? "none"
        ])
        return nil
    }


    private struct CalibrationResult {
        var best: LoopCandidate?
        var callsUsed: Int
        /// Fehlversuche wegen Serverüberlastung/Netzfehler (429, Timeout, -1004).
        var busyFailures: Int
    }

    /// Stellt den Ring-Radius ein und liefert den besten geprüften Kandidaten.
    ///
    /// Ziel ist eine Runde, die **etwas länger** als die Zieldistanz ist: Der
    /// Überschuss wird anschließend abgeschnitten (maximal so viel, wie der
    /// erlaubte Endabstand erlaubt). Dadurch stimmt die Distanz auch dann,
    /// wenn das Straßennetz nur Sprünge von 100–300 m zulässt.
    private func calibrateRing(
        for request: RouteRequest,
        headingDegrees: Double,
        vertices: Int,
        flavor: RoutingFlavor,
        budget: Int,
        startAttempt: Int,
        deadline: Date
    ) async -> CalibrationResult? {
        let target = request.targetDistanceMeters
        let gapLimit = request.effectiveLoopEndToleranceMeters
        var radius = target / ringRoutingFactor / ringPerimeterFactor(vertices: vertices)
        var lowRadius = radius * 0.30
        var highRadius = radius * 2.60
        // Angestrebte Überlänge: 4 % der Zielstrecke, aber nie mehr als
        // 85 % des erlaubten Endabstands (sonst würde das Kürzen scheitern).
        let overshoot = min(target * 0.04, gapLimit * 0.85)
        let goalLength = target + overshoot

        var best: LoopCandidate?
        var calls = 0
        var failures = 0
        var serverBusyFailures = 0
        var visitedRadii: [Double] = []

        for iteration in 0..<budget {
            // Zeitbudget: lieber eine gefundene Runde als ein ewiges Warten.
            if Date() >= deadline {
                record(.routing, "loop_search_timeout", request: request, fields: [
                    "heading": String(format: "%.1f", headingDegrees),
                    "shape": String(vertices),
                    "phase": "attempt",
                    "calls": String(calls)
                ])
                break
            }
            let attempt = startAttempt + iteration
            let waypoints = ringWaypoints(
                start: request.start,
                radiusMeters: radius,
                headingDegrees: headingDegrees,
                vertices: vertices
            )
            record(.routing, "routing_attempt", request: request, fields: [
                "mode": "loop_ring",
                "heading": String(format: "%.1f", headingDegrees),
                "shape": String(vertices),
                "iteration": String(attempt),
                "radius_m": String(format: "%.0f", radius),
                "waypoint_count": String(waypoints.count),
                "flavor": flavor.rawValue
            ])
            calls += 1
            let raw: [GeoPoint]
            do {
                raw = try await provider.route(
                    through: waypoints,
                    throughIntermediate: true,
                    flavor: flavor
                )
            } catch {
                failures += 1
                let code = DiagnosticErrorCode.routing(error)
                if code.hasPrefix("server_busy") || code.hasPrefix("url_error") {
                    serverBusyFailures += 1
                }
                record(.routing, "routing_failed", request: request, fields: [
                    "mode": "loop_ring",
                    "heading": String(format: "%.1f", headingDegrees),
                    "shape": String(vertices),
                    "iteration": String(attempt),
                    "radius_m": String(format: "%.0f", radius),
                    "error": code,
                    "busy_failures": String(serverBusyFailures)
                ])
                // Bei Überlastung/Netzfehler nicht den Radius verändern —
                // der Server hat nie geantwortet. Nach zwei Fehlern bricht
                // diese Form ab, damit der nächste Dienst (Valhalla) oder
                // eine andere Ringform die Chance bekommt.
                if serverBusyFailures >= 2 { break }
                continue
            }
            guard raw.count > 3 else {
                failures += 1
                radius = (lowRadius + highRadius) / 2
                continue
            }
            let variants = evaluateLoopVariants(
                raw: raw,
                request: request,
                radiusMeters: radius,
                vertices: vertices,
                flavor: flavor
            )
            guard var candidate = variants.first else { continue }
            for variant in variants {
                logCandidate(variant, request: request, heading: headingDegrees, iteration: attempt)
                if betterCandidate(variant, candidate) { candidate = variant }
            }
            record(.routing, "routing_succeeded", request: request, fields: [
                "mode": "loop_ring",
                "heading": String(format: "%.1f", headingDegrees),
                "shape": String(vertices),
                "iteration": String(attempt),
                "point_count": String(raw.count),
                "length_m": String(format: "%.2f", polylineLengthMeters(raw)),
                "flavor": flavor.rawValue
            ])
            if candidate.isAccepted {
                return CalibrationResult(best: candidate, callsUsed: calls, busyFailures: serverBusyFailures)
            }
            if best == nil || betterCandidate(candidate, best!) {
                best = candidate
            }

            // Nächster Radius: proportional zur Lücke zur Wunschlänge.
            let reference = candidate.rawLength > 0 ? candidate.rawLength : candidate.length
            if reference < goalLength {
                lowRadius = max(lowRadius, radius)
            } else {
                highRadius = min(highRadius, radius)
            }
            var next = radius * pow(max(0.2, goalLength / max(1, reference)), 0.95)
            if !next.isFinite { next = (lowRadius + highRadius) / 2 }
            next = min(max(next, lowRadius + 5), highRadius - 5)
            if highRadius - lowRadius < 20 {
                // Der Korridor ist ausgeschöpft: diese Form gibt auf, eine
                // andere Ringform bekommt die nächste Chance.
                break
            }
            if abs(next - radius) < 10 {
                next = (lowRadius + highRadius) / 2
            }
            if visitedRadii.contains(where: { abs($0 - next) < 8 }) {
                break
            }
            visitedRadii.append(radius)
            radius = next
        }

        if failures > 0 && best == nil {
            return CalibrationResult(best: nil, callsUsed: calls, busyFailures: serverBusyFailures)
        }
        record(.generation, "calibration_finished", request: request, fields: [
            "heading": String(format: "%.1f", headingDegrees),
            "shape": String(vertices),
            "flavor": flavor.rawValue,
            "attempts": String(calls),
            "failures": String(failures),
            "best_error_m": best.map { String(format: "%.2f", $0.distanceError) } ?? "none",
            "best_reasons": best.map { $0.reasons.isEmpty ? "none" : $0.reasons.joined(separator: "|") } ?? "none"
        ])
        return CalibrationResult(best: best, callsUsed: calls, busyFailures: serverBusyFailures)
    }

    // MARK: - Out-and-back

    /// Out-and-back-Kandidat („Einfach, Wende erlaubt“). Wiederholen der
    /// Straße ist ausdrücklich erlaubt. Zu lange Routen werden symmetrisch
    /// auf der bereits gerouteten Geometrie gekürzt.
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
    /// gewünschte Gesamtlänge.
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
        for point in prefix.dropLast().reversed() {
            result.append(point)
        }
        return result
    }

    // MARK: - Kandidaten-Batches

    /// Mehrere Kandidaten (verschiedene Richtungen). Die erste Runde nutzt
    /// drei parallel laufende Richtungen; weitere Richtungen werden nur
    /// nachgefordert, wenn die Auswahl nicht ausreicht.
    func generateCandidates(for request: RouteRequest, headings: [Double]? = nil) async -> [[GeoPoint]] {
        let deadline = Date().addingTimeInterval(loopSearchTimeout)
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
                if Date() >= deadline { break }
                out.append(contentsOf: await generateLoopBatch(for: request, headings: chunk, deadline: deadline))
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

    /// Drei Richtungen gleichzeitig statt sequenziell — der wichtigste
    /// Geschwindigkeitsfaktor.
    private func generateLoopBatch(for request: RouteRequest, headings: [Double], deadline: Date) async -> [[GeoPoint]] {
        switch headings.count {
        case 0:
            return []
        case 1:
            guard let loop = await generateLoop(for: request, headingDegrees: headings[0], deadline: deadline) else { return [] }
            return [loop]
        case 2:
            async let first = generateLoop(for: request, headingDegrees: headings[0], deadline: deadline)
            async let second = generateLoop(for: request, headingDegrees: headings[1], deadline: deadline)
            return [await first, await second].compactMap { $0 }
        default:
            async let first = generateLoop(for: request, headingDegrees: headings[0], deadline: deadline)
            async let second = generateLoop(for: request, headingDegrees: headings[1], deadline: deadline)
            async let third = generateLoop(for: request, headingDegrees: headings[2], deadline: deadline)
            return [await first, await second, await third].compactMap { $0 }
        }
    }

    // MARK: - Geometrie-Helfer

    private func offsetPoint(from start: GeoPoint, headingDegrees: Double,
                             distanceKm: Double) -> GeoPoint {
        let t = headingDegrees * .pi / 180
        let eastKm = distanceKm * cos(t)
        let northKm = distanceKm * sin(t)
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
