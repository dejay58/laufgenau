import XCTest
@testable import LaufGenau

/// Kern-Logik ohne Netzwerk/Hardware: Distanzen, Höhen-Glättung,
/// Generator-Konvergenz (FakeProvider), Manöver, Lauf-Fortschritt, Garmin-Encoder.
final class LaufGenauTests: XCTestCase {

    // MARK: Helfer

    private func offset(_ p: GeoPoint, eastMeters: Double, northMeters: Double) -> GeoPoint {
        GeoPoint(
            latitude: p.latitude + northMeters / 111_320,
            longitude: p.longitude + eastMeters / (111_320 * cos(p.latitude * .pi / 180))
        )
    }

    private struct FakeProvider: RoutingProvider {
        func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] { waypoints }
        func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
            Array(repeating: 0, count: max(1, polyline.count))
        }
    }

    private final class RouteCallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Bool] = []

        func record(_ value: Bool) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        var recorded: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private struct RecordingProvider: RoutingProvider {
        let recorder: RouteCallRecorder

        func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] {
            recorder.record(false)
            return waypoints
        }

        func route(through waypoints: [GeoPoint], throughIntermediate: Bool) async throws -> [GeoPoint] {
            recorder.record(throughIntermediate)
            return waypoints
        }

        func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
            Array(repeating: 0, count: max(1, polyline.count))
        }
    }

    /// Immer eine zu lange, geschlossen geroutete Route: Der Generator muss
    /// sie symmetrisch auf den harten Zielkorridor kürzen können.
    private struct FixedLongRouteProvider: RoutingProvider {
        func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] {
            guard let first = waypoints.first, let last = waypoints.last else { return [] }
            let middle = GeoPoint(latitude: first.latitude, longitude: first.longitude + 0.02)
            return [first, middle, last]
        }
        func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
            Array(repeating: 0, count: max(1, polyline.count))
        }
    }

    /// Simuliert einen OSRM-Server, der identische Start-/Endpunkte ablehnt.
    private struct SegmentFallbackProvider: RoutingProvider {
        func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] {
            if waypoints.count > 2, waypoints.first == waypoints.last {
                throw RoutingError.noRoute
            }
            return waypoints
        }
        func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
            Array(repeating: 0, count: max(1, polyline.count))
        }
    }

    /// Nur die neue Rundform mit fünf Zwischenpunkten liefert eine Route.
    private struct HigherVertexShapeProvider: RoutingProvider {
        func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] {
            guard waypoints.count == 7 else { throw RoutingError.noRoute }
            return waypoints
        }
        func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
            Array(repeating: 0, count: max(1, polyline.count))
        }
    }

    /// Gibt für Generator-Tests immer dieselbe Rohroute mit einem exact
    /// wiederholten Detour zurück.
    private struct FixedLoopProvider: RoutingProvider {
        let points: [GeoPoint]

        func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] {
            points
        }
        func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
            Array(repeating: 0, count: max(1, polyline.count))
        }
    }


    /// Simuliert ein Straßennetz, das den Ring um `scale` streckt
    /// (Straßen sind nie exakt gerade). Damit lässt sich die
    /// Ring-Kalibrierung samt Kürzen deterministisch prüfen.
    private struct ScaledRingProvider: RoutingProvider {
        let scale: Double

        func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] {
            guard let first = waypoints.first, waypoints.count > 2 else { return waypoints }
            return waypoints.map { point in
                GeoPoint(
                    latitude: first.latitude + (point.latitude - first.latitude) * scale,
                    longitude: first.longitude + (point.longitude - first.longitude) * scale
                )
            }
        }

        func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
            Array(repeating: 0, count: max(1, polyline.count))
        }
    }

    // MARK: Tests

    func testHaversineOneDegreeLatitude() {
        let d = haversineMeters(GeoPoint(latitude: 48, longitude: 16),
                                GeoPoint(latitude: 49, longitude: 16))
        XCTAssertEqual(d, 111_195, accuracy: 150)
    }

    func testElevationStatsFlatAndHill() {
        let flat = ElevationStats.gainAndRange(heights: [100, 100, 100, 100, 100])
        XCTAssertEqual(flat.gain, 0, accuracy: 0.01)
        XCTAssertEqual(flat.range, 0, accuracy: 0.01)

        let hill = ElevationStats.gainAndRange(heights: [0, 2, 4, 6, 8, 10, 10, 10])
        XCTAssertGreaterThan(hill.gain, 4)
        XCTAssertLessThan(hill.gain, 12)
        XCTAssertEqual(hill.range, 8, accuracy: 0.6) // geglättet: min 2, max 10
    }

    func testGeneratorConvergesWithFakeProvider() async {
        let start = GeoPoint(latitude: 0, longitude: 0)
        let request = RouteRequest(start: start, targetDistanceMeters: 2000,
                                   maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
                                   surface: .mixed, trafficAvoidance: 0)
        let generator = RouteGenerator(provider: FakeProvider())
        let loop = await generator.generateLoop(for: request, headingDegrees: 30)
        XCTAssertNotNil(loop)
        if let loop {
            let length = polylineLengthMeters(loop)
            XCTAssertEqual(length, 2000, accuracy: 60) // ±3 % mit Polygon-Fakeprovider
        }
    }

    func testLoopUsesThroughAndOutAndBackKeepsBreakpoints() async {
        let recorder = RouteCallRecorder()
        let generator = RouteGenerator(provider: RecordingProvider(recorder: recorder))
        let start = GeoPoint(latitude: 0, longitude: 0)
        var request = RouteRequest(
            start: start,
            targetDistanceMeters: 2000,
            maxElevationGainMeters: 50,
            maxElevationRangeMeters: 50,
            surface: .mixed,
            trafficAvoidance: 0
        )

        _ = await generator.generateLoop(for: request, headingDegrees: 30)
        request.routeKind = .simpleOutAndBack
        _ = await generator.generateOutAndBack(for: request, headingDegrees: 30)

        let flags = recorder.recorded
        XCTAssertEqual(flags.first, true, "Rundkurse müssen through-Zwischenpunkte verwenden")
        XCTAssertTrue(flags.contains(false), "Out-and-back muss den bisherigen Breakpoint-Pfad nutzen")
    }

    func testValhallaLoopLocationTypes() {
        let types: [String?] = (0..<5).map {
            OSRMRoutingProvider.valhallaLocationType(
                for: $0,
                waypointCount: 5,
                throughIntermediate: true
            )
        }
        XCTAssertEqual(types, ["break", "through", "through", "through", "break"])

        let breakTypes: [String?] = (0..<5).map {
            OSRMRoutingProvider.valhallaLocationType(
                for: $0,
                waypointCount: 5,
                throughIntermediate: false
            )
        }
        XCTAssertTrue(breakTypes.allSatisfy { $0 == nil })
    }

    func testManeuverExtractorOnSquare() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var points: [GeoPoint] = []
        // Quadrat 100 m, Punkte alle 20 m, geschlossen
        let corners = [(0.0, 0.0), (100.0, 0.0), (100.0, 100.0), (0.0, 100.0), (0.0, 0.0)]
        for side in 0..<4 {
            let (x1, y1) = corners[side]; let (x2, y2) = corners[side + 1]
            for step in 0..<5 {
                let t = Double(step) / 5
                points.append(offset(origin, eastMeters: x1 + (x2 - x1) * t,
                                     northMeters: y1 + (y2 - y1) * t))
            }
        }
        points.append(offset(origin, eastMeters: 0, northMeters: 0))
        let maneuvers = ManeuverExtractor.extract(from: points)
        XCTAssertGreaterThanOrEqual(maneuvers.count, 3)
    }

    func testRunEngineProgressAndOffRoute() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let route = (0...5).map { offset(origin, eastMeters: Double($0) * 100, northMeters: 0) }
        let engine = RunEngine(route: route, maneuvers: [])
        let t0 = Date()

        let middle = engine.update(with: LocationFix(point: offset(origin, eastMeters: 250, northMeters: 0), timestamp: t0))
        XCTAssertFalse(middle.isOffRoute)
        XCTAssertEqual(middle.remainingMeters, 250, accuracy: 30)

        let off = engine.update(with: LocationFix(point: offset(origin, eastMeters: 260, northMeters: 120), timestamp: t0.addingTimeInterval(5)))
        XCTAssertTrue(off.isOffRoute)
        XCTAssertFalse(off.offRouteAlert) // erst nach 10 s Alarm

        let stillOff = engine.update(with: LocationFix(point: offset(origin, eastMeters: 260, northMeters: 120), timestamp: t0.addingTimeInterval(20)))
        XCTAssertTrue(stillOff.offRouteAlert)
    }

    func testTraceAttributeAggregationWithIndexSlicing() {
        // lengths sind NICHT 1:1 zu edges — Länge kommt aus begin..<end.
        let edges = [
            TraceAttributeScorer.Edge(surface: "compacted", roadClass: "track",
                                      beginShapeIndex: 0, endShapeIndex: 2),
            TraceAttributeScorer.Edge(surface: "paved_smooth", roadClass: "secondary",
                                      beginShapeIndex: 2, endShapeIndex: 3),
        ]
        let result = TraceAttributeScorer.aggregate(
            edges: edges, lengths: [1.0, 1.0, 2.0],
            busyRoadClasses: ["secondary"]
        )
        XCTAssertEqual(result.surface["compacted"] ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(result.surface["paved_smooth"] ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(result.busy, 0.5, accuracy: 0.001)
    }

    func testLoopRankingPrefersNoTurnaround() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let points = [origin, offset(origin, eastMeters: 100, northMeters: 0)]
        let loop = RouteCandidate(
            polyline: points, distanceMeters: 5000, elevationGainMeters: 10,
            elevationRangeMeters: 10, surfaceShares: nil, busyRoadShare: nil,
            maneuvers: [Maneuver(pointIndex: 1, distanceAlongMeters: 1000, kind: .right, instructionDE: "Rechts abbiegen")]
        )
        let turnaround = RouteCandidate(
            polyline: points, distanceMeters: 5000, elevationGainMeters: 10,
            elevationRangeMeters: 10, surfaceShares: nil, busyRoadShare: nil,
            maneuvers: [Maneuver(pointIndex: 1, distanceAlongMeters: 1000, kind: .uTurn, instructionDE: "Kehren und zurücklaufen")]
        )
        let request = RouteRequest(
            start: origin, targetDistanceMeters: 5000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0, routeKind: .loopNoTurnaround
        )
        let ranked = RouteScorer(provider: FakeProvider()).ranked([turnaround, loop], for: request)
        XCTAssertFalse(ranked[0].hasTurnaround)
        XCTAssertTrue(ranked[1].hasTurnaround)
    }

    func testOutAndBackWithFakeProvider() async {
        let start = GeoPoint(latitude: 0, longitude: 0)
        let request = RouteRequest(
            start: start, targetDistanceMeters: 2000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0, routeKind: .simpleOutAndBack
        )
        let route = await RouteGenerator(provider: FakeProvider())
            .generateOutAndBack(for: request, headingDegrees: 30)
        XCTAssertNotNil(route)
        if let route {
            XCTAssertEqual(route.first, start)
            XCTAssertEqual(route.last, start)
            XCTAssertEqual(polylineLengthMeters(route), 2000, accuracy: 60)
        }
    }

    func testOutAndBackTrimsLongRouteToTargetDistance() async {
        let start = GeoPoint(latitude: 0, longitude: 0)
        let request = RouteRequest(
            start: start, targetDistanceMeters: 2000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0, routeKind: .simpleOutAndBack
        )
        let route = await RouteGenerator(provider: FixedLongRouteProvider())
            .generateOutAndBack(for: request, headingDegrees: 30)
        XCTAssertNotNil(route)
        if let route {
            XCTAssertEqual(route.first, start)
            XCTAssertEqual(route.last, start)
            XCTAssertLessThanOrEqual(abs(polylineLengthMeters(route) - 2000), 100)
        }
    }

    func testOutAndBackUsesSegmentsWhenRepeatedEndpointIsRejected() async {
        let start = GeoPoint(latitude: 0, longitude: 0)
        let request = RouteRequest(
            start: start, targetDistanceMeters: 2000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0, routeKind: .simpleOutAndBack
        )
        let route = await RouteGenerator(provider: SegmentFallbackProvider())
            .generateOutAndBack(for: request, headingDegrees: 30)
        XCTAssertNotNil(route)
        if let route {
            XCTAssertEqual(route.first, start)
            XCTAssertEqual(route.last, start)
        }
    }

    func testLoopGeneratorTriesHigherVertexShape() async {
        let start = GeoPoint(latitude: 48.2, longitude: 16.37)
        let request = RouteRequest(
            start: start, targetDistanceMeters: 5000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0,
            routeKind: .loopNoTurnaround, loopEndToleranceMeters: 300
        )
        let loop = await RouteGenerator(provider: HigherVertexShapeProvider())
            .generateLoop(for: request, headingDegrees: 30)
        XCTAssertNotNil(loop)
    }

    func testValhallaPolyline6Decoder() {
        // Gesechsteilsstellige Polyline mit positiven und negativen Deltas.
        // Dadurch wird auch die bitweise Komplementierung negativer Werte geprüft.
        guard let points = OSRMRoutingProvider.decodePolyline6("_do}zA_vjg^onTonT~f^~wq@"),
              points.count == 3 else {
            XCTFail("Polyline konnte nicht mit drei Punkten dekodiert werden")
            return
        }
        let expected = [
            GeoPoint(latitude: 48.21, longitude: 16.39),
            GeoPoint(latitude: 48.221, longitude: 16.401),
            GeoPoint(latitude: 48.205, longitude: 16.375)
        ]
        for (point, wanted) in zip(points, expected) {
            XCTAssertEqual(point.latitude, wanted.latitude, accuracy: 0.000001)
            XCTAssertEqual(point.longitude, wanted.longitude, accuracy: 0.000001)
        }
    }

    func testDistanceToleranceIsCappedAtOneHundredMeters() {
        let request = RouteRequest(
            start: GeoPoint(latitude: 48.2, longitude: 16.37),
            targetDistanceMeters: 5000,
            maxElevationGainMeters: 50,
            maxElevationRangeMeters: 50,
            surface: .mixed,
            trafficAvoidance: 1
        )
        XCTAssertEqual(request.toleranceMeters, 100)
        XCTAssertTrue(request.avoidBusyRoads)

        // Lange Läufe: 2 % sind bei 10 km 200 m — der frühere Deckel von
        // 100 m hat in Schönbrunn eine geometrisch perfekte Runde verworfen.
        let longRun = RouteRequest(
            start: GeoPoint(latitude: 48.2, longitude: 16.37),
            targetDistanceMeters: 10000,
            maxElevationGainMeters: 50,
            maxElevationRangeMeters: 50,
            surface: .mixed,
            trafficAvoidance: 0
        )
        XCTAssertEqual(longRun.toleranceMeters, 200)
        let ultra = RouteRequest(
            start: GeoPoint(latitude: 48.2, longitude: 16.37),
            targetDistanceMeters: 30000,
            maxElevationGainMeters: 50,
            maxElevationRangeMeters: 50,
            surface: .mixed,
            trafficAvoidance: 0
        )
        XCTAssertEqual(ultra.toleranceMeters, 250)
    }

    /// Grenze ist ausschließlich der Höhenunterschied (höchster minus
    /// tiefster Punkt) — nicht die Summe der Bergauf-Meter.
    /// Log 2026-12-31: 9,9-km-Runde mit 38 m Höhenunterschied wurde wegen
    /// 51 m *Anstieg* verworfen.
    func testElevationBudgetUsesRangeOnly() {
        let request = RouteRequest(
            start: GeoPoint(latitude: 48.2, longitude: 16.37),
            targetDistanceMeters: 10000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0,
            routeKind: .loopNoTurnaround, loopEndToleranceMeters: 300
        )
        let polyline = [GeoPoint(latitude: 48.2, longitude: 16.37),
                        GeoPoint(latitude: 48.201, longitude: 16.371),
                        GeoPoint(latitude: 48.2, longitude: 16.37)]
        func candidate(gain: Double, range: Double) -> RouteCandidate {
            RouteCandidate(polyline: polyline, distanceMeters: 10000,
                           elevationGainMeters: gain, elevationRangeMeters: range,
                           surfaceShares: nil, busyRoadShare: nil, maneuvers: [],
                           routeKind: .loopNoTurnaround, loopAnalysis: LoopAnalyzer.analyze(polyline: polyline))
        }
        // 51 m Anstieg, aber nur 38 m Höhenunterschied -> im Budget
        XCTAssertTrue(request.elevationWithinBudget(candidate(gain: 51, range: 38)))
        // 57,75 m Höhenunterschied -> über Budget, aber innerhalb der Toleranz
        XCTAssertFalse(request.elevationWithinBudget(candidate(gain: 87, range: 57.75)))
        XCTAssertTrue(request.elevationWithinTolerance(candidate(gain: 87, range: 57.75)))
        // 78 m Höhenunterschied -> auch mit Toleranz zu viel
        XCTAssertFalse(request.elevationWithinTolerance(candidate(gain: 120, range: 78)))
        // Ohne Höhendaten nie „im Budget"
        XCTAssertFalse(request.elevationWithinBudget(candidate(gain: -1, range: -1)))
    }

    /// Höhenbudget: 1 m über dem Wunsch darf keine Runde vernichten
    /// (Log 2026-12-31: 10-km-Runde mit 51,00 m Anstieg bei Budget 50 m).
    func testElevationBudgetTolerance() {
        func request(gain: Double, range: Double) -> RouteRequest {
            RouteRequest(
                start: GeoPoint(latitude: 48.2, longitude: 16.37),
                targetDistanceMeters: 10000,
                maxElevationGainMeters: gain, maxElevationRangeMeters: range,
                surface: .mixed, trafficAvoidance: 0,
                routeKind: .loopNoTurnaround, loopEndToleranceMeters: 300
            )
        }
        // 15 % von 50 m = 7,5 m, mindestens aber 10 m Toleranz
        XCTAssertEqual(request(gain: 50, range: 50).elevationToleranceMeters, 10)
        XCTAssertEqual(request(gain: 200, range: 200).elevationToleranceMeters, 30)
        XCTAssertEqual(request(gain: 0, range: 0).elevationToleranceMeters, 10)
    }

    /// Oberflächen-Klassen aus Valhalla kommen als englische OSM-Tags an —
    /// in der App müssen sie deutsch und lesbar erscheinen.
    func testSurfaceLabelsAreGerman() {
        XCTAssertEqual(surfaceLabel(for: "paved_smooth"), "Asphalt glatt")
        XCTAssertEqual(surfaceLabel(for: "paved"), "Asphalt/Beton")
        XCTAssertEqual(surfaceLabel(for: "unpaved"), "unbefestigt")
        XCTAssertEqual(surfaceLabel(for: "gravel"), "Schotter")
        XCTAssertEqual(surfaceLabel(for: "compacted"), "wassergebundene Decke")
        XCTAssertEqual(surfaceLabel(for: "unknown"), "unbekannt")
        // Unbekannte Klasse bleibt lesbar statt roh mit Unterstrichen
        XCTAssertEqual(surfaceLabel(for: "some_new_class"), "some new class")
    }

    /// Weicher Endabstand: Der Wunschwert bleibt streng, aber eine Runde mit
    /// längerem Rückweg wird nicht mehr komplett verworfen (Log 2026-12-30:
    /// 315/348 m Rückweg bei 300 m Limit → „keine Route").
    func testEndGapIsSoftAboveZero() {
        func request(gap: Double) -> RouteRequest {
            RouteRequest(
                start: GeoPoint(latitude: 48.2, longitude: 16.37),
                targetDistanceMeters: 5000,
                maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
                surface: .mixed, trafficAvoidance: 0,
                routeKind: .loopNoTurnaround, loopEndToleranceMeters: gap
            )
        }
        XCTAssertEqual(request(gap: 300).effectiveLoopEndToleranceMeters, 300)
        XCTAssertEqual(request(gap: 300).relaxedLoopEndToleranceMeters, 480)
        // Endabstand 0 heißt „geschlossen" — dort bleibt es streng.
        XCTAssertEqual(request(gap: 0).relaxedLoopEndToleranceMeters,
                       request(gap: 0).effectiveLoopEndToleranceMeters)
    }

    /// Abstandsbewusstes Kürzen: Von zwei Schnittpunkten im Toleranzkorridor
    /// gewinnt der startnächste, nicht der exakt auf der Zieldistanz.
    func testTrimPrefersCutNearStart() {
        func offset(_ origin: GeoPoint, east: Double, north: Double) -> GeoPoint {
            GeoPoint(latitude: origin.latitude + north / 111_320.0,
                     longitude: origin.longitude + east / (111_320.0 * cos(origin.latitude * .pi / 180)))
        }
        let origin = GeoPoint(latitude: 48.0257, longitude: 16.7787)
        // Rechteck 500 x 900 -> 2800 m, danach ein 700-m-Schwanz nach Osten
        var ring: [GeoPoint] = [
            origin,
            offset(origin, east: 500, north: 0),
            offset(origin, east: 500, north: 900),
            offset(origin, east: 0, north: 900),
            offset(origin, east: 0, north: 0)
        ]
        for step in 1...35 { ring.append(offset(origin, east: Double(step) * 20, north: 0)) }
        let total = polylineLengthMeters(ring)
        // 650 m Schwanz weg: Der Ring schließt bei 2800 m, das liegt im
        // Korridor 2850 ± 95 — dort ist derAbstand zum Start 0 m.
        let target = total - 650
        let near = LoopGeometry.trimTailNearStart(ring, targetMeters: target, toleranceMeters: 95)
        XCTAssertNotNil(near)
        guard let near else { return }
        XCTAssertEqual(near.length, target, accuracy: 100)
        XCTAssertLessThan(near.endGap, 20,
                          "Schnitt am Ringende statt auf der Zieldistanz")
    }

    /// Start-/Zielzone: Ein Rücklauf direkt am Start ist unvermeidbar und darf
    /// eine Runde nicht ungültig machen; in der Streckenmitte bleibt er ein
    /// Fehler. (Diagnose 2026-12-30: 42 von 42 Kandidaten scheiterten an genau
    /// dieser Zählung.)
    func testStartZoneIsExemptFromRetraceAndCrossing() {
        func offset(_ origin: GeoPoint, east: Double, north: Double) -> GeoPoint {
            GeoPoint(latitude: origin.latitude + north / 111_320.0,
                     longitude: origin.longitude + east / (111_320.0 * cos(origin.latitude * .pi / 180)))
        }
        let origin = GeoPoint(latitude: 48.0257, longitude: 16.7787)
        let corner = [offset(origin, east: 1000, north: 0),
                      offset(origin, east: 1000, north: 1000),
                      offset(origin, east: 0, north: 1000)]
        let nearStart = [offset(origin, east: 0, north: 40),
                         offset(origin, east: 0, north: 20)]
        let loop = [origin] + corner + nearStart + [origin]
        let quality = LoopGeometry.quality(of: loop)
        XCTAssertEqual(quality.retraces, 0)
        XCTAssertTrue(quality.isSimpleLoop)

        var outAndBack: [GeoPoint] = [origin]
        for step in 1...20 { outAndBack.append(offset(origin, east: Double(step) * 60, north: 0)) }
        for step in (1...19).reversed() { outAndBack.append(offset(origin, east: Double(step) * 60, north: 0)) }
        XCTAssertGreaterThan(LoopGeometry.quality(of: outAndBack).retraces, 0)
    }

    func testTraceAnalysisListsCrossingsInRouteOrder() {
        let edges = [
            TraceAttributeScorer.Edge(
                surface: "paved", roadClass: "residential", use: "road", names: ["Nebenstraße"],
                beginShapeIndex: 0, endShapeIndex: 1
            ),
            TraceAttributeScorer.Edge(
                surface: "paved", roadClass: "secondary", use: "pedestrian_crossing", names: ["Hauptstraße"],
                beginShapeIndex: 1, endShapeIndex: 2
            ),
            TraceAttributeScorer.Edge(
                surface: "compacted", roadClass: "track", use: "footway", names: nil,
                beginShapeIndex: 2, endShapeIndex: 3
            )
        ]
        let result = TraceAttributeScorer.aggregateAnalysis(
            edges: edges,
            lengths: [1, 1, 1, 1],
            busyRoadClasses: ["secondary"]
        )
        XCTAssertTrue(result.hasData)
        XCTAssertEqual(result.crossings.count, 1)
        XCTAssertEqual(result.crossings.first?.kindDE, "Fußgängerüberquerung")
        XCTAssertEqual(result.crossings.first?.name, "Hauptstraße")
        XCTAssertGreaterThan(result.sideRoad, 0)
        XCTAssertEqual(result.busy, 1.0 / 3.0, accuracy: 0.001)
    }

    func testRemainingTextGerman() {
        XCTAssertEqual(VoiceNavigator.remainingText(remainingMeters: 4500),
                       "Noch 4,5 Kilometer bis zum Ziel")
        XCTAssertEqual(VoiceNavigator.remainingText(remainingMeters: 4000),
                       "Noch 4 Kilometer bis zum Ziel")
        XCTAssertEqual(VoiceNavigator.remainingText(remainingMeters: 500),
                       "Noch 500 Meter bis zum Ziel")
    }

    func testLoopAnalyzerSquareIsSimpleLoop() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var points: [GeoPoint] = []
        let corners = [(0.0, 0.0), (100.0, 0.0), (100.0, 100.0), (0.0, 100.0), (0.0, 0.0)]
        for side in 0..<4 {
            let (x1, y1) = corners[side]
            let (x2, y2) = corners[side + 1]
            for step in 0..<5 {
                let t = Double(step) / 5
                points.append(offset(origin, eastMeters: x1 + (x2 - x1) * t,
                                     northMeters: y1 + (y2 - y1) * t))
            }
        }
        points.append(offset(origin, eastMeters: 0, northMeters: 0))
        let analysis = LoopAnalyzer.analyze(polyline: points)
        XCTAssertTrue(analysis.isSimpleLoop)
        XCTAssertEqual(analysis.repeatedEdgeCount, 0)
    }

    func testLoopAnalyzerOutAndBackIsNotSimpleLoop() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var points: [GeoPoint] = []
        for step in 0...10 {
            points.append(offset(origin, eastMeters: Double(step) * 50, northMeters: 0))
        }
        for step in (0...9).reversed() {
            points.append(offset(origin, eastMeters: Double(step) * 50, northMeters: 0))
        }
        let analysis = LoopAnalyzer.analyze(polyline: points)
        XCTAssertFalse(analysis.isSimpleLoop)
        XCTAssertGreaterThan(analysis.repeatedEdgeCount, 0)
    }

    func testRankingPrefersSimpleLoopWithinElevationBudget() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let points = [origin, offset(origin, eastMeters: 100, northMeters: 0)]
        func candidate(distance: Double, gain: Double, simple: Bool) -> RouteCandidate {
            RouteCandidate(
                polyline: points, distanceMeters: distance,
                elevationGainMeters: gain, elevationRangeMeters: gain,
                surfaceShares: nil, busyRoadShare: nil, maneuvers: [],
                routeKind: .loopNoTurnaround,
                loopAnalysis: LoopAnalysis(
                    repeatedEdgeCount: simple ? 0 : 5,
                    revisitedCellCount: simple ? 0 : 3,
                    isSimpleLoop: simple
                )
            )
        }
        let request = RouteRequest(
            start: origin, targetDistanceMeters: 5000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0, routeKind: .loopNoTurnaround
        )
        let scorer = RouteScorer(provider: FakeProvider())
        // Einfache Schleife + im Budget schlägt kürzere, aber doppelte/hügelige Strecken.
        let best = candidate(distance: 5100, gain: 40, simple: true)
        let repeated = candidate(distance: 5000, gain: 10, simple: false)
        let hilly = candidate(distance: 5000, gain: 90, simple: true)
        let ranked = scorer.ranked([repeated, hilly, best], for: request)
        XCTAssertEqual(ranked.first?.distanceMeters, 5100)
        XCTAssertTrue(ranked.first?.loopAnalysis.isSimpleLoop == true)
        XCTAssertLessThanOrEqual(ranked.first?.elevationGainMeters ?? .infinity, 50)
    }

    func testGarminEncoderFlattens() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let polyline = (0..<10).map { offset(origin, eastMeters: Double($0) * 50, northMeters: 0) }
        let candidate = RouteCandidate(
            polyline: polyline, distanceMeters: 450,
            elevationGainMeters: 0, elevationRangeMeters: 0,
            surfaceShares: nil, busyRoadShare: nil,
            maneuvers: [Maneuver(pointIndex: 5, distanceAlongMeters: 250, kind: .right, instructionDE: "Rechts abbiegen")]
        )
        let payload = GarminCourseEncoder().encode(candidate)
        XCTAssertEqual(payload.points.count, 30)      // 10 Punkte × 3 Zahlen
        XCTAssertEqual(payload.turns, [5, 2])         // Punkt 5, rechts
        XCTAssertEqual(payload.totalMeters, 450)
    }

    func testLoopAnalyzerAllowsConfiguredEndGap() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let corners = [
            (0.0, 0.0), (100.0, 0.0), (100.0, 100.0),
            (0.0, 100.0), (0.0, 50.0)
        ]
        var points: [GeoPoint] = []
        for side in 0..<(corners.count - 1) {
            let (x1, y1) = corners[side]
            let (x2, y2) = corners[side + 1]
            for step in 0..<5 {
                let t = Double(step) / 5
                points.append(offset(origin, eastMeters: x1 + (x2 - x1) * t,
                                     northMeters: y1 + (y2 - y1) * t))
            }
        }
        points.append(offset(origin, eastMeters: 0, northMeters: 50))
        let analysis = LoopAnalyzer.analyze(polyline: points)
        XCTAssertTrue(analysis.isSimpleLoop)
        XCTAssertEqual(analysis.startEndGapMeters, 50, accuracy: 5)

        var request = RouteRequest(
            start: origin, targetDistanceMeters: 400,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0,
            routeKind: .loopNoTurnaround, loopEndToleranceMeters: 100
        )
        let candidate = RouteCandidate(
            polyline: points, distanceMeters: 350,
            elevationGainMeters: 0, elevationRangeMeters: 0,
            surfaceShares: nil, busyRoadShare: nil, maneuvers: [],
            routeKind: .loopNoTurnaround, loopAnalysis: analysis
        )
        XCTAssertTrue(candidate.isValidLoop(for: request))
        request.loopEndToleranceMeters = 0
        XCTAssertFalse(candidate.isValidLoop(for: request))
    }

    func testLoopAnalyzerStillRejectsOutAndBack() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var points: [GeoPoint] = []
        for step in 0...10 {
            points.append(offset(origin, eastMeters: Double(step) * 50, northMeters: 0))
        }
        for step in (0...9).reversed() {
            points.append(offset(origin, eastMeters: Double(step) * 50, northMeters: 0))
        }
        let analysis = LoopAnalyzer.analyze(polyline: points)
        XCTAssertFalse(analysis.isSimpleLoop)
        XCTAssertGreaterThan(analysis.repeatedEdgeCount, 0)
    }

    func testRouteSimplifierRemovesDetourUsingOnlyOriginalEdges() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let start = origin
        let a = offset(origin, eastMeters: 100, northMeters: 0)
        let b = offset(origin, eastMeters: 100, northMeters: 100)
        let c = offset(origin, eastMeters: 0, northMeters: 100)
        let detour = offset(origin, eastMeters: 150, northMeters: 50)
        let raw = [start, a, b, detour, b, c, start]
        let expected = [start, a, b, c, start]

        let candidates = RouteSimplifier.simplifiedCandidates(from: raw)
        XCTAssertTrue(candidates.contains { $0.polyline == expected })
        for candidate in candidates {
            XCTAssertTrue(RouteSimplifier.containsOnlyOriginalEdges(raw, candidate.polyline))
        }
        guard let simplified = candidates.first(where: { $0.polyline == expected }) else {
            XCTFail("Die einfache Dreiecks-Schleife wurde nicht gefunden")
            return
        }
        XCTAssertTrue(LoopAnalyzer.analyze(polyline: simplified.polyline).isSimpleLoop)
        XCTAssertFalse(ManeuverExtractor.extract(from: simplified.polyline)
            .contains { $0.kind == .uTurn })
        XCTAssertFalse(LoopAnalyzer.analyze(polyline: raw).isSimpleLoop)
    }

    func testRouteSimplifierFindsExactClosedLoopWithZeroTolerance() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let a = offset(origin, eastMeters: 100, northMeters: 0)
        let b = offset(origin, eastMeters: 100, northMeters: 100)
        let c = offset(origin, eastMeters: 0, northMeters: 100)
        let raw = [origin, a, b, c, origin]
        let candidates = RouteSimplifier.simplifiedCandidates(
            from: raw,
            endpointToleranceMeters: 0
        )
        XCTAssertTrue(candidates.contains {
            $0.kind == .closed && $0.polyline == raw
        })
    }

    func testRouteSimplifierRejectsThreePointOutAndBack() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let far = offset(origin, eastMeters: 200, northMeters: 0)
        let raw = [origin, far, origin]
        let candidates = RouteSimplifier.simplifiedCandidates(from: raw)
        XCTAssertTrue(candidates.isEmpty)
        XCTAssertFalse(LoopAnalyzer.analyze(polyline: raw).isSimpleLoop)
    }

    func testRouteSimplifierKeepsNearStartEndpointAndRejectsOutAndBack() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let a = offset(origin, eastMeters: 100, northMeters: 0)
        let b = offset(origin, eastMeters: 100, northMeters: 100)
        let c = offset(origin, eastMeters: 0, northMeters: 100)
        let detour = offset(origin, eastMeters: 150, northMeters: 50)
        let nearStart = GeoPoint(latitude: origin.latitude + 0.000001, longitude: origin.longitude)
        let raw = [origin, a, b, detour, b, c, nearStart]
        let candidates = RouteSimplifier.simplifiedCandidates(from: raw, endpointToleranceMeters: 5)

        XCTAssertTrue(candidates.contains {
            $0.polyline.last == nearStart && $0.polyline.count >= 4
        })
        for candidate in candidates {
            XCTAssertTrue(RouteSimplifier.containsOnlyOriginalEdges(raw, candidate.polyline))
            XCTAssertLessThanOrEqual(
                haversineMeters(candidate.polyline.first!, candidate.polyline.last!),
                5.01
            )
        }

        let outAndBack = [origin, a, offset(origin, eastMeters: 200, northMeters: 0), a, origin]
        XCTAssertFalse(LoopAnalyzer.analyze(polyline: outAndBack).isSimpleLoop)
        XCTAssertTrue(RouteSimplifier.simplifiedCandidates(from: outAndBack).allSatisfy {
            !LoopAnalyzer.analyze(polyline: $0.polyline).isSimpleLoop
        })
    }

    func testRouteSimplifierDoesNotCollapseLongClosedRoute() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var raw: [GeoPoint] = [origin]
        // Eine lange, bereits geschlossene Route ohne wiederholte innere Knoten.
        // Der Endpunkt ist absichtlich derselbe GeoPoint wie der Startpunkt.
        for index in 0..<40 {
            let angle = Double(index) * 2 * Double.pi / 40
            raw.append(offset(
                origin,
                eastMeters: cos(angle) * 1_000,
                northMeters: sin(angle) * 1_000
            ))
        }
        raw.append(origin)

        XCTAssertEqual(RouteSimplifier.eraseExactLoops(raw), raw)
        let candidates = RouteSimplifier.simplifiedCandidates(
            from: raw,
            endpointToleranceMeters: 0
        )
        XCTAssertTrue(candidates.contains {
            $0.kind == .closed && $0.polyline == raw
        })
    }

    func testRouteSimplifierKeepsLongRouteAndSeparateStartReturnLoops() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let a = offset(origin, eastMeters: 1_000, northMeters: 0)
        let b = offset(origin, eastMeters: 1_000, northMeters: 1_000)
        let c = offset(origin, eastMeters: -1_000, northMeters: 1_000)
        let d = offset(origin, eastMeters: -1_000, northMeters: 0)
        let firstLoop = [origin, a, b, origin]
        let secondLoop = [origin, c, d, origin]
        let raw = [origin, a, b, origin, c, d, origin]

        // Der wiederholte Startpunkt darf nicht den Weg davor löschen.
        XCTAssertEqual(RouteSimplifier.eraseExactLoops(raw), raw)
        let candidates = RouteSimplifier.simplifiedCandidates(
            from: raw,
            endpointToleranceMeters: 0
        )
        XCTAssertTrue(candidates.contains { $0.polyline == raw })
        XCTAssertTrue(candidates.contains { $0.polyline == firstLoop })
        XCTAssertTrue(candidates.contains { $0.polyline == secondLoop })
        for candidate in candidates {
            XCTAssertTrue(RouteSimplifier.containsOnlyOriginalEdges(raw, candidate.polyline))
        }
    }

    func testLoopGeneratorReturnsSimplifiedValidLoop() async {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let a = offset(origin, eastMeters: 100, northMeters: 0)
        let b = offset(origin, eastMeters: 100, northMeters: 100)
        let c = offset(origin, eastMeters: 0, northMeters: 100)
        let detour = offset(origin, eastMeters: 150, northMeters: 50)
        let raw = [origin, a, b, detour, b, c, origin]
        let expected = [origin, a, b, c, origin]
        let request = RouteRequest(
            start: origin,
            targetDistanceMeters: polylineLengthMeters(expected),
            maxElevationGainMeters: 50,
            maxElevationRangeMeters: 50,
            surface: .mixed,
            trafficAvoidance: 0,
            routeKind: .loopNoTurnaround,
            loopEndToleranceMeters: 0
        )
        let diagnostics = RouteDiagnostics(requestID: "test-simplified-loop")
        var generator = RouteGenerator(provider: FixedLoopProvider(points: raw))
        generator.diagnostics = diagnostics
        let route = await generator.generateLoop(for: request, headingDegrees: 30)

        XCTAssertEqual(route, expected)
        XCTAssertTrue(LoopAnalyzer.analyze(polyline: route ?? []).isSimpleLoop)
        XCTAssertFalse((route ?? []).isEmpty)
        XCTAssertGreaterThanOrEqual(diagnostics.value("geometry_check"), 1)
    }

    func testRouteDiagnosticsKeepFailureCategoriesSeparate() {
        let diagnostics = RouteDiagnostics(requestID: "test-request")
        diagnostics.record(.routing, "routing_attempt")
        diagnostics.record(.routing, "routing_failed")
        diagnostics.record(.geometry, "geometry_rejected")
        diagnostics.record(.distance, "distance_rejected")
        diagnostics.record(.elevation, "elevation_missing")

        XCTAssertEqual(diagnostics.value("routing_attempt"), 1)
        XCTAssertEqual(diagnostics.value("routing_failed"), 1)
        XCTAssertEqual(diagnostics.value("geometry_rejected"), 1)
        XCTAssertEqual(diagnostics.value("distance_rejected"), 1)
        XCTAssertEqual(diagnostics.value("elevation_missing"), 1)
        XCTAssertEqual(diagnostics.value("elevation_budget_rejected"), 0)
    }

    func testRoutingDiagnosticUsesStableErrorCode() {
        XCTAssertEqual(DiagnosticErrorCode.routing(RoutingError.noRoute), "no_route")
        XCTAssertEqual(DiagnosticErrorCode.routing(RoutingError.heightDataUnavailable), "height_data_unavailable")
        XCTAssertEqual(DiagnosticErrorCode.routing(RoutingError.timeout), "timeout")
        XCTAssertEqual(
            DiagnosticErrorCode.routing(RoutingError.serverBusy(statusCode: 429)),
            "server_busy_429"
        )
    }

    // MARK: - Rundkurs-Geometrie (2026-12-30)

    /// Ein Stichweg (hin und zurück auf demselben Weg) wird entfernt und
    /// hinterlässt einen ehrlichen Rundkurs.
    func testEraseSpursRemovesOutAndBackSpur() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        let a = offset(origin, eastMeters: 400, northMeters: 0)
        let b = offset(origin, eastMeters: 400, northMeters: 400)
        let spur = offset(origin, eastMeters: 520, northMeters: 200)
        let c = offset(origin, eastMeters: 0, northMeters: 400)
        let raw = [origin, a, b, spur, b, c, origin]
        let cleaned = LoopGeometry.eraseSpurs(raw)
        XCTAssertEqual(cleaned, [origin, a, b, c, origin])
        XCTAssertTrue(LoopGeometry.quality(of: cleaned).isSimpleLoop)
        XCTAssertGreaterThan(LoopGeometry.quality(of: raw).retraces, 0)
    }

    /// Kürzen trifft die Zieldistanz auf den Meter genau.
    func testTrimTailHitsExactDistance() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var square: [GeoPoint] = []
        let corners = [(0.0, 0.0), (1000.0, 0.0), (1000.0, 1000.0), (0.0, 1000.0), (0.0, 0.0)]
        for side in 0..<4 {
            let (x1, y1) = corners[side]
            let (x2, y2) = corners[side + 1]
            for step in 0..<20 {
                let t = Double(step) / 20
                square.append(offset(origin, eastMeters: x1 + (x2 - x1) * t,
                                     northMeters: y1 + (y2 - y1) * t))
            }
        }
        square.append(origin)
        let total = polylineLengthMeters(square)
        let trimmed = LoopGeometry.trimTail(square, to: total - 350)
        XCTAssertEqual(polylineLengthMeters(trimmed), total - 350, accuracy: 1.0)
        XCTAssertEqual(trimmed.first, square.first)
    }

    /// Rücklauf (dieselbe Straße hin und zurück) wird erkannt, ein Kreis nicht.
    func testRetraceDetection() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var outAndBack: [GeoPoint] = []
        for step in 0...20 {
            outAndBack.append(offset(origin, eastMeters: Double(step) * 40, northMeters: 0))
        }
        for step in (0...19).reversed() {
            outAndBack.append(offset(origin, eastMeters: Double(step) * 40, northMeters: 0))
        }
        XCTAssertGreaterThan(LoopGeometry.quality(of: outAndBack).retraces, 0)
        XCTAssertFalse(LoopGeometry.quality(of: outAndBack).isSimpleLoop)

        var circle: [GeoPoint] = []
        for degree in stride(from: 0.0, through: 360.0, by: 3.0) {
            circle.append(offset(origin, eastMeters: cos(degree * .pi / 180) * 500,
                                 northMeters: sin(degree * .pi / 180) * 500))
        }
        let quality = LoopGeometry.quality(of: circle)
        XCTAssertEqual(quality.retraces, 0)
        XCTAssertEqual(quality.selfIntersections, 0)
        XCTAssertTrue(quality.isSimpleLoop)
    }

    /// Zwei parallele Straßen 25 m auseinander sind KEIN Rücklauf — die alte
    /// 3-m-Rasterprüfung hatte genau das fälschlich verworfen.
    func testNearbyParallelStreetsAreNotARetrace() {
        let origin = GeoPoint(latitude: 48.2, longitude: 16.37)
        var points: [GeoPoint] = []
        for step in 0...20 {
            points.append(offset(origin, eastMeters: Double(step) * 25, northMeters: 0))
        }
        for step in 0...20 {
            points.append(offset(origin, eastMeters: 500 - Double(step) * 25, northMeters: 25))
        }
        XCTAssertEqual(LoopGeometry.quality(of: points).retraces, 0)
    }

    /// Überlange Runde: Der Generator kürzt auf die Zieldistanz und hält den
    /// erlaubten Endabstand ein.
    func testLoopGeneratorTrimsOverlongRingToTarget() async {
        let start = GeoPoint(latitude: 48.2, longitude: 16.37)
        let request = RouteRequest(
            start: start, targetDistanceMeters: 5000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0,
            routeKind: .loopNoTurnaround, loopEndToleranceMeters: 300
        )
        let route = await RouteGenerator(provider: ScaledRingProvider(scale: 1.03))
            .generateLoop(for: request, headingDegrees: 0)
        XCTAssertNotNil(route)
        guard let route else { return }
        XCTAssertEqual(polylineLengthMeters(route), 5000, accuracy: 5)
        let gap = haversineMeters(route.first!, route.last!)
        XCTAssertLessThanOrEqual(gap, 300)
        XCTAssertTrue(LoopGeometry.quality(of: route).isSimpleLoop)
    }

    /// Endabstand 0: Der Generator liefert eine geschlossene Runde, deren
    /// Länge im Toleranzkorridor liegt (kein Kürzen möglich).
    func testLoopGeneratorClosesLoopWhenEndGapIsZero() async {
        let start = GeoPoint(latitude: 48.2, longitude: 16.37)
        let request = RouteRequest(
            start: start, targetDistanceMeters: 5000,
            maxElevationGainMeters: 50, maxElevationRangeMeters: 50,
            surface: .mixed, trafficAvoidance: 0,
            routeKind: .loopNoTurnaround, loopEndToleranceMeters: 0
        )
        let route = await RouteGenerator(provider: ScaledRingProvider(scale: 1.03))
            .generateLoop(for: request, headingDegrees: 0)
        XCTAssertNotNil(route)
        guard let route else { return }
        XCTAssertLessThanOrEqual(haversineMeters(route.first!, route.last!), 35)
        XCTAssertLessThanOrEqual(abs(polylineLengthMeters(route) - 5000), 100)
        XCTAssertTrue(LoopAnalyzer.analyze(polyline: route).isSimpleLoop)
    }
}
