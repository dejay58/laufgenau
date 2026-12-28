import Foundation

/// OSRM-Fußprofil (public-Instanz zum Starten; später eigener Server).
/// Prototyp-verifiziert (docs/PROTOTYP_M0.md): Endpunkt
/// `routing.openstreetmap.de/routed-foot/route/v1/driving`,
/// Antwort mit `geometries=geojson` liefert [[lon,lat],…].
/// Höhen: Valhalla-public `/height` (DEM). Beide Endpunkte konfigurierbar.
struct OSRMRoutingProvider: RoutingProvider {
    var baseURL = "https://routing.openstreetmap.de/routed-foot/route/v1/driving"
    var heightURL = "https://valhalla1.openstreetmap.de/height"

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
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingError.httpError }
        let decoded = try JSONDecoder().decode(OSRMResponse.self, from: data)
        guard decoded.code == "Ok", let route = decoded.routes.first else { throw RoutingError.noRoute }
        return route.geometry.coordinates.map { GeoPoint(latitude: $0[1], longitude: $0[0]) }
    }

    private struct HeightRequest: Encodable {
        struct ShapePoint: Encodable { var lat: Double; var lon: Double }
        var shape: [ShapePoint]
        var range_height: Bool
    }
    private struct HeightResponse: Decodable { var height: [Double] }

    func elevations(along polyline: [GeoPoint]) async throws -> [Double] {
        let samples = ElevationStats.resampled(polyline, stepMeters: 25)
        let body = HeightRequest(
            shape: samples.map { HeightRequest.ShapePoint(lat: $0.latitude, lon: $0.longitude) },
            range_height: true
        )
        var request = URLRequest(url: URL(string: heightURL)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingError.httpError }
        return try JSONDecoder().decode(HeightResponse.self, from: data).height
    }
}

enum RoutingError: Error {
    case badURL, httpError, noRoute
}