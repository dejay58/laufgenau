import Foundation

/// Lokal gespeicherte Favoriten-Route (offline verfügbar).
struct SavedRoute: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var savedAt: Date
    var polyline: [GeoPoint]
    var distanceMeters: Double
    var elevationGainMeters: Double
    var elevationRangeMeters: Double
    var surfaceShares: [String: Double]?
    var busyRoadShare: Double?
    var sideRoadShare: Double?
    var crossings: [RouteCrossing]?
    var routeKindRaw: String

    var routeKind: RouteKind {
        RouteKind(rawValue: routeKindRaw) ?? .loopNoTurnaround
    }

    init(
        id: UUID = UUID(),
        name: String,
        savedAt: Date = Date(),
        candidate: RouteCandidate
    ) {
        self.id = id
        self.name = name
        self.savedAt = savedAt
        self.polyline = candidate.polyline
        self.distanceMeters = candidate.distanceMeters
        self.elevationGainMeters = candidate.elevationGainMeters
        self.elevationRangeMeters = candidate.elevationRangeMeters
        self.surfaceShares = candidate.surfaceShares
        self.busyRoadShare = candidate.busyRoadShare
        self.sideRoadShare = candidate.sideRoadShare
        self.crossings = candidate.crossings
        self.routeKindRaw = candidate.routeKind.rawValue
    }

    /// Wandelt die gespeicherte Route wieder in einen nutzbaren `RouteCandidate` um.
    func toCandidate() -> RouteCandidate {
        let maneuvers = ManeuverExtractor.extract(from: polyline)
        let loopAnalysis = LoopAnalyzer.analyze(polyline: polyline)
        return RouteCandidate(
            polyline: polyline,
            distanceMeters: distanceMeters,
            elevationGainMeters: elevationGainMeters,
            elevationRangeMeters: elevationRangeMeters,
            surfaceShares: surfaceShares,
            busyRoadShare: busyRoadShare,
            sideRoadShare: sideRoadShare,
            crossings: crossings,
            maneuvers: maneuvers,
            routeKind: routeKind,
            loopAnalysis: loopAnalysis
        )
    }
}

/// Verwaltet gespeicherte Favoriten lokal als JSON-Datei im Documents-Ordner.
@MainActor
final class SavedRoutesStore: ObservableObject {
    static let shared = SavedRoutesStore()

    @Published private(set) var routes: [SavedRoute] = []

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.fileURL = docs.appendingPathComponent("runningmaps_saved_routes.json")
        }
        load()
    }

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            routes = []
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            routes = try decoder.decode([SavedRoute].self, from: data)
        } catch {
            routes = []
        }
    }

    private func persist() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted]
            let data = try encoder.encode(routes)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Best-effort Persistenz: keine App-Unterbrechung bei Schreibfehler.
        }
    }

    func isSaved(_ candidate: RouteCandidate) -> Bool {
        savedRoute(matching: candidate) != nil
    }

    func savedRoute(matching candidate: RouteCandidate) -> SavedRoute? {
        routes.first { saved in
            abs(saved.distanceMeters - candidate.distanceMeters) < 1.0 &&
            saved.polyline.count == candidate.polyline.count &&
            saved.polyline.first == candidate.polyline.first
        }
    }

    @discardableResult
    func save(candidate: RouteCandidate, name: String? = nil) -> SavedRoute {
        let kmText = String(format: "%.1f km", candidate.distanceMeters / 1000.0)
        let defaultName = "\(kmText) · \(candidate.routeKind == .loopNoTurnaround ? "Runde" : "Strecke")"
        let cleanName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? defaultName
        let item = SavedRoute(name: cleanName, candidate: candidate)
        routes.insert(item, at: 0)
        persist()
        return item
    }

    func delete(id: UUID) {
        routes.removeAll { $0.id == id }
        persist()
    }

    func delete(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) {
            routes.remove(at: index)
        }
        persist()
    }

    func rename(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = routes.firstIndex(where: { $0.id == id }) else { return }
        routes[idx].name = trimmed
        persist()
    }
}
