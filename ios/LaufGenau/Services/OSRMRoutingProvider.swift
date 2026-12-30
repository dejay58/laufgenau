import Foundation

/// OSRM-Fußprofil (public-Instanz zum Starten; später eigener Server).
/// Prototyp-verifiziert (docs/PROTOTYP_M0.md): Endpunkt
/// `routing.openstreetmap.de/routed-foot/route/v1/driving`,
/// Antwort mit `geometries=geojson` liefert [[lon,lat],…].
/// Höhen: Valhalla-public `/height` (DEM). Beide Endpunkte konfigurierbar.
struct OSRMRoutingProvider: RoutingProvider {
    var baseURL = "https://routing.openstreetmap.de/routed-foot/route/v1/driving"
    var heightURL = "https://valhalla1.openstreetmap.de/height"
    var valhallaRouteURL = "https://valhalla1.openstreetmap.de/route"
    var maxRetries = 2

    /// Zeitlimit für einen einzelnen HTTP-Aufruf. Ohne Deckel konnte ein
    /// hängender Aufruf das Zeitbudget der ganzen Suche überschreiten.
    var requestTimeout: TimeInterval = 8

    /// Harte Wanduhr-Grenze für einen Aufruf samt Wiederholungen.
    var retryBudget: TimeInterval = 11
    /// Fußgänger-Costing bevorzugt Footways/Sidewalks und damit möglichst
    /// Seitenstraßen. Bei false bleibt das bisherige OSRM-Routing aktiv.
    var preferSideRoads = false
    var avoidBusyRoads = false

    init(
        baseURL: String = "https://routing.openstreetmap.de/routed-foot/route/v1/driving",
        heightURL: String = "https://valhalla1.openstreetmap.de/height",
        valhallaRouteURL: String = "https://valhalla1.openstreetmap.de/route",
        maxRetries: Int = 2,
        preferSideRoads: Bool = false,
        avoidBusyRoads: Bool = false
    ) {
        self.baseURL = baseURL
        self.heightURL = heightURL
        self.valhallaRouteURL = valhallaRouteURL
        self.maxRetries = maxRetries
        self.preferSideRoads = preferSideRoads
        self.avoidBusyRoads = avoidBusyRoads
    }

    /// Bremse für alle parallelen Anfragen. Die öffentlichen Dienste drosseln
    /// heftig, wenn drei Rundkurs-Richtungen gleichzeitig rechnen (Log
    /// 2026-12-30: 14 von 44 Aufrufen mit 429/-1004). Statt jeden Aufruf
    /// einzeln neu zu versuchen, warten danach *alle* kurz — das bricht die
    /// Rückkopplung, die eine Suche auf 200 s streckte.
    private actor ThrottleGate {
        private var nextAllowed = Date.distantPast

        func wait() async {
            let now = Date()
            guard nextAllowed > now else { return }
            let nanoseconds = UInt64(min(4.0, nextAllowed.timeIntervalSince(now)) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
        }

        func penalize(_ seconds: Double) {
            nextAllowed = max(nextAllowed, Date().addingTimeInterval(seconds))
        }
    }

    private let throttle = ThrottleGate()

    /// Kennung für die öffentlichen OSM-Dienste (hilft bei Rate-Limits).
    private static let userAgent = "RunningMaps/0.6 (iOS; Laufrouten-Planer)"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private func fetchWithRetry(_ originalRequest: URLRequest) async throws -> Data {
        var request = originalRequest
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.timeoutInterval <= 0 || request.timeoutInterval > requestTimeout {
            request.timeoutInterval = requestTimeout
        }
        let began = Date()
        var lastError: Error = RoutingError.httpError
        for attempt in 0...maxRetries {
            do {
                let (data, response) = try await Self.session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw RoutingError.httpError
                }
                if http.statusCode == 200 {
                    return data
                }
                // Bei 429 (Rate-Limit) oder 5xx (Server-Fehler) kurz warten und erneut versuchen
                if http.statusCode == 429 || (500...599).contains(http.statusCode) {
                    lastError = RoutingError.serverBusy(statusCode: http.statusCode)
                } else {
                    throw RoutingError.httpError
                }
            } catch let error as URLError {
                if error.code == .timedOut {
                    lastError = RoutingError.timeout
                } else if error.code == .notConnectedToInternet || error.code == .networkConnectionLost {
                    lastError = RoutingError.offline
                } else {
                    lastError = error
                }
            } catch {
                throw error
            }
            if Date().timeIntervalSince(began) > retryBudget {
                break
            }
            if attempt < maxRetries {
                // Öffentliche Instanzen antworten bei drei parallelen
                // Rundkurs-Anfragen häufig mit 429. Deshalb wächst die Pause
                // deutlich (0,5 s → 1,5 s → 3 s), statt den Lauf zu verlieren.
                let seconds: [Double] = [0.6, 1.8, 3.0]
                let delay = seconds[min(attempt, seconds.count - 1)]
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        throw lastError
    }

    private struct OSRMResponse: Decodable {
        struct Route: Decodable {
            struct Geometry: Decodable { var coordinates: [[Double]] }
            var geometry: Geometry
            var distance: Double
        }
        var code: String
        var routes: [Route]
    }

    func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint] {
        try await route(through: waypoints, throughIntermediate: false, flavor: .automatic)
    }

    func route(through waypoints: [GeoPoint], throughIntermediate: Bool) async throws -> [GeoPoint] {
        try await route(
            through: waypoints,
            throughIntermediate: throughIntermediate,
            flavor: .automatic
        )
    }

    func route(
        through waypoints: [GeoPoint],
        throughIntermediate: Bool,
        flavor: RoutingFlavor
    ) async throws -> [GeoPoint] {
        switch flavor {
        case .automatic:
            if throughIntermediate || preferSideRoads || avoidBusyRoads {
                return try await valhallaRoute(
                    through: waypoints,
                    throughIntermediate: throughIntermediate
                )
            }
            return try await osrmRoute(through: waypoints, continueStraight: false)
        case .osrm:
            return try await osrmRoute(through: waypoints, continueStraight: false)
        case .osrmContinueStraight:
            return try await osrmRoute(through: waypoints, continueStraight: true)
        case .valhalla:
            return try await valhallaRoute(
                through: waypoints,
                throughIntermediate: throughIntermediate
            )
        }
    }

    /// OSRM-Routing mit optionaler U-Turn-Beschränkung an Wegpunkten.
    /// Die Rundkurs-Geometrie wird zusätzlich lokal validiert; der Server-
    /// Parameter ersetzt diese Prüfung nicht.
    private func osrmRoute(
        through waypoints: [GeoPoint],
        continueStraight: Bool
    ) async throws -> [GeoPoint] {
        guard waypoints.count >= 2 else { throw RoutingError.noRoute }
        let coords = waypoints.map { "\($0.longitude),\($0.latitude)" }.joined(separator: ";")
        var urlString = "\(baseURL)/\(coords)?overview=full&steps=false&geometries=geojson"
        if continueStraight {
            urlString += "&continue_straight=true"
        }
        guard let url = URL(string: urlString) else { throw RoutingError.badURL }
        let data = try await fetchWithRetry(URLRequest(url: url))
        let decoded = try JSONDecoder().decode(OSRMResponse.self, from: data)
        guard decoded.code == "Ok", let route = decoded.routes.first,
              route.geometry.coordinates.allSatisfy({ $0.count >= 2 }) else {
            throw RoutingError.noRoute
        }
        return route.geometry.coordinates.map {
            GeoPoint(latitude: $0[1], longitude: $0[0])
        }
    }

    private struct ValhallaRouteRequest: Encodable {
        struct Location: Encodable {
            var lat: Double
            var lon: Double
            var type: String?
        }
        struct PedestrianOptions: Encodable {
            var walkway_factor: Double
            var sidewalk_factor: Double
            var alley_factor: Double
            var driveway_factor: Double
        }
        struct CostingOptions: Encodable { var pedestrian: PedestrianOptions }
        var locations: [Location]
        var costing: String
        var costing_options: CostingOptions
        var format: String
    }

    private struct ValhallaRouteResponse: Decodable {
        struct Route: Decodable { var geometry: String }
        var code: String
        var routes: [Route]
    }

    /// Valhalla liefert bei format=osrm eine Polyline mit Precision 6.
    /// So kann derselbe RoutingProvider Höhen- und Routing-Aufrufe nutzen.
    static func valhallaLocationType(
        for index: Int,
        waypointCount: Int,
        throughIntermediate: Bool
    ) -> String? {
        // Nil wird vom JSONEncoder weggelassen. Dadurch bleibt der bisherige
        // Request für Out-and-back und andere Nicht-Loop-Routen inhaltlich unverändert.
        guard throughIntermediate else { return nil }
        let isIntermediate = index > 0 && index < waypointCount - 1
        return isIntermediate ? "through" : "break"
    }

    private func valhallaRoute(through waypoints: [GeoPoint], throughIntermediate: Bool) async throws -> [GeoPoint] {
        guard waypoints.count >= 2, let url = URL(string: valhallaRouteURL) else {
            throw RoutingError.badURL
        }
        let options = ValhallaRouteRequest.PedestrianOptions(
            walkway_factor: preferSideRoads ? 0.5 : 1.0,
            sidewalk_factor: preferSideRoads ? 0.5 : 1.0,
            alley_factor: preferSideRoads ? 0.8 : 2.0,
            driveway_factor: avoidBusyRoads ? 3.0 : 5.0
        )
        let body = ValhallaRouteRequest(
            locations: waypoints.enumerated().map { index, point in
                // Breakpoints erzwingen an beliebigen Polygon-Eckpunkten
                // häufig einen Rückweg auf dieselbe Straße. `through` lässt
                // Valhalla die Zwischeneckpunkte als Durchgangsziele behandeln.
                return ValhallaRouteRequest.Location(
                    lat: point.latitude,
                    lon: point.longitude,
                    type: Self.valhallaLocationType(
                        for: index,
                        waypointCount: waypoints.count,
                        throughIntermediate: throughIntermediate
                    )
                )
            },
            costing: "pedestrian",
            costing_options: ValhallaRouteRequest.CostingOptions(pedestrian: options),
            format: "osrm"
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let data = try await fetchWithRetry(request)
        let decoded = try JSONDecoder().decode(ValhallaRouteResponse.self, from: data)
        guard decoded.code == "Ok", let geometry = decoded.routes.first?.geometry,
              let points = Self.decodePolyline6(geometry) else {
            throw RoutingError.noRoute
        }
        return points
    }

    static func decodePolyline6(_ encoded: String) -> [GeoPoint]? {
        let bytes = Array(encoded.utf8)
        var index = 0
        var latitude = 0, longitude = 0
        var points: [GeoPoint] = []

        func readDelta() -> Int? {
            var result = 0, shift = 0
            while index < bytes.count {
                let byte = Int(bytes[index]) - 63
                index += 1
                guard byte >= 0 else { return nil }
                result += (byte & 31) << shift
                shift += 5
                if byte < 32 {
                    // Polyline kodiert negative Werte mit bitweiser Komplementierung:
                    // 1 bedeutet -1, 3 bedeutet -2 usw. Ein einfaches `-magnitude`
                    // würde insbesondere bei -1 zu 0 statt -1 dekodieren.
                    return (result & 1) == 1 ? ~(result >> 1) : (result >> 1)
                }
                guard shift <= 60 else { return nil }
            }
            return nil
        }

        while index < bytes.count {
            guard let deltaLatitude = readDelta(), let deltaLongitude = readDelta() else { return nil }
            latitude += deltaLatitude
            longitude += deltaLongitude
            points.append(GeoPoint(
                latitude: Double(latitude) / 1_000_000,
                longitude: Double(longitude) / 1_000_000
            ))
        }
        return points.count > 1 ? points : nil
    }

    private struct HeightRequest: Encodable {
        struct ShapePoint: Encodable { var lat: Double; var lon: Double }
        var shape: [ShapePoint]
        /// Valhalla erwartet `range` (nicht `range_height`). False liefert das
        /// benötigte eindimensionale `height`-Array.
        var range: Bool
    }
    private struct HeightResponse: Decodable { var height: [Double?] }

    func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
        let samples = ElevationStats.resampled(polyline, stepMeters: 25)
        let body = HeightRequest(
            shape: samples.map { HeightRequest.ShapePoint(lat: $0.latitude, lon: $0.longitude) },
            range: false
        )
        guard let url = URL(string: heightURL) else { throw RoutingError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let data = try await fetchWithRetry(request)
        let response = try JSONDecoder().decode(HeightResponse.self, from: data).height
        // Ein unvollständiges oder mit null gefülltes Profil darf nicht als
        // flach oder als eingehaltenes Höhenbudget interpretiert werden.
        guard response.count == samples.count else { throw RoutingError.heightDataUnavailable }
        var heights: [Double] = []
        heights.reserveCapacity(response.count)
        for sample in response {
            guard let height = sample else { throw RoutingError.heightDataUnavailable }
            heights.append(height)
        }
        return heights
    }
}

enum RoutingError: Error, LocalizedError {
    case badURL
    case httpError
    case serverBusy(statusCode: Int)
    case noRoute
    case heightDataUnavailable
    case timeout
    case offline

    var errorDescription: String? {
        switch self {
        case .badURL:
            return "Ungültige Routing-Adresse."
        case .httpError:
            return "Der Routing-Server hat einen Fehler gemeldet. Bitte erneut versuchen."
        case .serverBusy(let code):
            return "Routing-Server ist gerade ausgelastet (HTTP \(code)). Bitte kurz warten und erneut versuchen."
        case .noRoute:
            return "Für diese Punkte konnte keine Laufstrecke gefunden werden."
        case .heightDataUnavailable:
            return "Für die gesamte Strecke stehen keine vollständigen Höhendaten zur Verfügung."
        case .timeout:
            return "Zeitüberschreitung beim Routing-Server. Bitte erneut versuchen."
        case .offline:
            return "Keine Internetverbindung. Gespeicherte Favoriten sind offline verfügbar."
        }
    }
}