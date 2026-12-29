import Foundation

/// Surface-, Verkehrs- und Überquerungsdaten über Valhalla `trace_attributes`.
/// Die Basis-OSM-Tags sind nicht vollständig in Valhalla enthalten. Deshalb
/// wird eine erkannte Überquerung nicht ungeprüft als Zebrastreifen bezeichnet.
struct TraceAttributeScorer: Sendable {
    var endpoint = "https://valhalla1.openstreetmap.de/trace_attributes"
    var busyRoadClasses: Set<String> = ["motorway", "trunk", "primary", "secondary"]

    struct TraceAnalysis: Sendable {
        var surface: [String: Double]
        var busy: Double
        var sideRoad: Double
        var crossings: [RouteCrossing]
        var hasData: Bool
    }

    struct Edge: Decodable {
        var surface: String? = nil
        var roadClass: String? = nil
        var use: String? = nil
        var names: [String]? = nil
        var beginShapeIndex: Int? = nil
        var endShapeIndex: Int? = nil
        enum CodingKeys: String, CodingKey {
            case surface
            case roadClass = "road_class"
            case use
            case names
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

    /// Liefert alle benötigten Anteile in einem einzigen Serveraufruf.
    func analyze(along polyline: [GeoPoint]) async throws -> TraceAnalysis {
        let samples = ElevationStats.resampled(polyline, stepMeters: 25)
        guard samples.count >= 2 else {
            return TraceAnalysis(surface: [:], busy: 0, sideRoad: 0, crossings: [], hasData: false)
        }
        var shape = samples.map { TraceRequest.ShapePoint(lat: $0.latitude, lon: $0.longitude, type: nil) }
        shape[shape.startIndex].type = "break"
        shape[shape.index(before: shape.endIndex)].type = "break"

        let body = TraceRequest(
            shape: shape, costing: "pedestrian", shape_match: "map_snap", generalize: 0,
            filters: TraceRequest.Filters(
                attributes: ["edge.road_class", "edge.surface", "edge.use", "edge.names",
                             "edge.begin_shape_index", "edge.end_shape_index",
                             "shape_attributes.length"],
                action: "include"
            )
        )
        guard let url = URL(string: endpoint) else { throw RoutingError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingError.httpError }
        let decoded = try JSONDecoder().decode(TraceResponse.self, from: data)
        return Self.aggregateAnalysis(
            edges: decoded.edges,
            lengths: decoded.shape_attributes.length,
            busyRoadClasses: busyRoadClasses
        )
    }

    /// Bestehende Schnittstelle für Aufrufer, die nur Surface und Verkehr brauchen.
    func shares(along polyline: [GeoPoint]) async throws -> (surface: [String: Double], busy: Double) {
        let result = try await analyze(along: polyline)
        return (result.surface, result.busy)
    }

    /// Reine Aggregation (testbar): Edge-Länge per Index-Slicing.
    static func aggregate(edges: [Edge], lengths: [Double], busyRoadClasses: Set<String>)
        -> (surface: [String: Double], busy: Double) {
        let result = aggregateAnalysis(edges: edges, lengths: lengths, busyRoadClasses: busyRoadClasses)
        return (result.surface, result.busy)
    }

    static func aggregateAnalysis(edges: [Edge], lengths: [Double], busyRoadClasses: Set<String>) -> TraceAnalysis {
        let sideRoadClasses: Set<String> = ["residential", "unclassified", "service_other", "track"]
        let sideRoadUses: Set<String> = ["footway", "sidewalk", "path", "pedestrian", "track"]
        var bySurfaceKm: [String: Double] = [:]
        var busyKm = 0.0, totalKm = 0.0, sideRoadKm = 0.0
        var detected: [RouteCrossing] = []
        var distanceBeforeEdge = 0.0

        for edge in edges {
            guard let begin = edge.beginShapeIndex, let end = edge.endShapeIndex,
                  begin >= 0, end <= lengths.count, begin <= end else { continue }
            let length = lengths[begin..<end].reduce(0, +)
            guard length >= 0 else { continue }
            let edgeStart = distanceBeforeEdge
            distanceBeforeEdge += length
            totalKm += length
            bySurfaceKm[edge.surface ?? "unbekannt", default: 0] += length

            let roadClass = edge.roadClass?.lowercased()
            let use = edge.use?.lowercased()
            if let roadClass, busyRoadClasses.contains(roadClass) { busyKm += length }
            if (roadClass.map { sideRoadClasses.contains($0) } ?? false)
                || (use.map { sideRoadUses.contains($0) } ?? false) {
                sideRoadKm += length
            }

            if use == "pedestrian_crossing" || use == "crossing" {
                detected.append(RouteCrossing(
                    distanceAlongMeters: edgeStart + length / 2,
                    kindDE: "Fußgängerüberquerung",
                    detailDE: "OSM/Valhalla erkannt; Zebra-Markierung ist nicht immer hinterlegt.",
                    name: edge.names?.first(where: { !$0.isEmpty })
                ))
            }
        }

        guard totalKm > 0 else {
            return TraceAnalysis(surface: [:], busy: 0, sideRoad: 0, crossings: [], hasData: false)
        }
        detected.sort { $0.distanceAlongMeters < $1.distanceAlongMeters }
        var crossings: [RouteCrossing] = []
        for crossing in detected {
            // Valhalla kann dieselbe Überquerung auf mehreren Edges zerlegen.
            if let last = crossings.last,
               abs(last.distanceAlongMeters - crossing.distanceAlongMeters) < 12 {
                continue
            }
            crossings.append(crossing)
        }
        return TraceAnalysis(
            surface: bySurfaceKm.mapValues { $0 / totalKm },
            busy: busyKm / totalKm,
            sideRoad: sideRoadKm / totalKm,
            crossings: crossings,
            hasData: true
        )
    }
}
