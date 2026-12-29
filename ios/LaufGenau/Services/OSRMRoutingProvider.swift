import Foundation

/// OSRM-Fußprofil (public-Instanz zum Starten; später eigener Server).
/// Prototyp-verifiziert (docs/PROTOTYP_M0.md): Endpunkt
/// `routing.openstreetmap.de/routed-foot/route/v1/driving`,
/// Antwort mit `geometries=geojson` liefert [[lon,lat],…].
/// Höhen: Valhalla-public `/height` (DEM). Beide Endpunkte konfigurierbar.
struct OSRMRoutingProvider: RoutingProvider {
    var baseURL = "https://routing.openstreetmap.de/routed-foot/route/v1/driving"
    var heightURL = "https://valhalla1.openstreetmap.de/height"
    var maxRetries = 2

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private func fetchWithRetry(_ request: URLRequest) async throws -> Data {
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
            if attempt < maxRetries {
                let delayNs = UInt64(attempt == 0 ? 400_000_000 : 1_000_000_000)
                try? await Task.sleep(nanoseconds: delayNs)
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
        let coords = waypoints.map { "\($0.longitude),\($0.latitude)" }.joined(separator: ";")
        guard let url = URL(string: "\(baseURL)/\(coords)?overview=full&steps=false&geometries=geojson") else {
            throw RoutingError.badURL
        }
        let data = try await fetchWithRetry(URLRequest(url: url))
        let decoded = try JSONDecoder().decode(OSRMResponse.self, from: data)
        guard decoded.code == "Ok", let route = decoded.routes.first else { throw RoutingError.noRoute }
        return route.geometry.coordinates.map { GeoPoint(latitude: $0[1], longitude: $0[0]) }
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