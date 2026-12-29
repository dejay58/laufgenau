import Foundation

/// Surface- & Verkehrs-Scoring über Valhalla `trace_attributes`
/// (prototyp-verifiziert, docs/PROTOTYP_M0.md §7):
/// - Pro OSM-Edge: `surface` (paved_smooth/compacted/dirt/…) + `road_class`.
/// - Edge-Länge = Summe von `shape_attributes.length[begin..<end]`
///   (Achtung: lengths sind NICHT 1:1 zu den Edges — Index-Slicing nötig!).
/// - "busy" = motorway/trunk/primary/secondary (Anteil an Gesamtlänge).
struct TraceAttributeScorer: Sendable {
    var endpoint = "https://valhalla1.openstreetmap.de/trace_attributes"
    var busyRoadClasses: Set<String> = ["motorway", "trunk", "primary", "secondary"]

    struct Edge: Decodable {
        var surface: String?
        var roadClass: String?
        var beginShapeIndex: Int?
        var endShapeIndex: Int?
        enum CodingKeys: String, CodingKey {
            case surface
            case roadClass = "road_class"
            case beginShapeIndex = "begin_shape_index"
            case endShapeIndex = "end_shape_index"
        }
    }

    private struct TraceRequest: Encodable {
        struct ShapePoint: Encodable { var lat: Double; var lon: Double; var type: String? }
        struct Filters: Encodable {
            var attributes: [String]
            var action: String
        }
        var shape: [ShapePoint]
        var costing: String
        var shape_match: String
        var generalize: Int
        var filters: Filters
    }

    private struct TraceResponse: Decodable {
        struct ShapeAttributes: Decodable { var length: [Double] }
        var edges: [Edge]
        var shape_attributes: ShapeAttributes
    }

    /// Liefert (Surface-Anteile roh je Valhalla-Wert, Busy-Anteil) je 0…1.
    func shares(along polyline: [GeoPoint]) async throws -> (surface: [String: Double], busy: Double) {
        let samples = ElevationStats.resampled(polyline, stepMeters: 25)
        guard samples.count >= 2 else { return ([:], 0) }
        var shape = samples.map { TraceRequest.ShapePoint(lat: $0.latitude, lon: $0.longitude, type: nil) }
        shape[shape.startIndex].type = "break"
        shape[shape.index(before: shape.endIndex)].type = "break"

        let body = TraceRequest(
            shape: shape, costing: "pedestrian", shape_match: "map_snap", generalize: 0,
            filters: TraceRequest.Filters(
                attributes: ["edge.road_class", "edge.surface",
                             "edge.begin_shape_index", "edge.end_shape_index",
                             "shape_attributes.length"],
                action: "include"
            )
        )
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingError.httpError }
        let decoded = try JSONDecoder().decode(TraceResponse.self, from: data)
        return Self.aggregate(edges: decoded.edges, lengths: decoded.shape_attributes.length,
                              busyRoadClasses: busyRoadClasses)
    }

    /// Reine Aggregation (testbar): Edge-Länge per Index-Slicing.
    static func aggregate(edges: [Edge], lengths: [Double], busyRoadClasses: Set<String>)
        -> (surface: [String: Double], busy: Double) {
        var bySurfaceKm: [String: Double] = [:]
        var busyKm = 0.0, totalKm = 0.0
        for edge in edges {
            guard let begin = edge.beginShapeIndex, let end = edge.endShapeIndex,
                  begin >= 0, end <= lengths.count, begin <= end else { continue }
            let length = lengths[begin..<end].reduce(0, +)
            totalKm += length
            bySurfaceKm[edge.surface ?? "unbekannt", default: 0] += length
            if let roadClass = edge.roadClass, busyRoadClasses.contains(roadClass) { busyKm += length }
        }
        guard totalKm > 0 else { return ([:], 0) }
        return (bySurfaceKm.mapValues { $0 / totalKm }, busyKm / totalKm)
    }
}
