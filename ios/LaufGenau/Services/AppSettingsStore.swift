import Foundation

/// Persistiert sämtliche Einstellungen des Hauptbildschirms lokal.
/// Die Werte werden bei jeder Änderung in UserDefaults geschrieben und
/// beim nächsten App-Start wiederhergestellt — auch Kartenstil und
/// Endabstand der Runde.
@MainActor
final class AppSettingsStore: ObservableObject {
    static let shared = AppSettingsStore()

    private struct StoredSettings: Codable {
        var targetKm: Double
        var maxElevationMeters: Double
        var surfaceRaw: String
        var trafficAvoidance: Double
        var routeKindRaw: String
        var loopEndToleranceMeters: Double
        var mapStyleRaw: String
    }

    private let defaults = UserDefaults.standard
    private let storageKey = "runningmaps.settings.v1"

    @Published var targetKm: Double = 5.0 { didSet { persist() } }
    @Published var maxElevationMeters: Double = 50 { didSet { persist() } }
    @Published var surface: SurfacePreset = .unpavedPreferred { didSet { persist() } }
    /// Schalter statt Regler: Ein/Aus für viel befahrene Straßen.
    @Published var avoidBusyRoads: Bool = true { didSet { persist() } }
    /// Kompatibilität für bestehende RouteRequest-Aufrufe und alte Einstellungen.
    var trafficAvoidance: Double {
        get { avoidBusyRoads ? 1 : 0 }
        set { avoidBusyRoads = newValue >= 0.5 }
    }
    @Published var routeKind: RouteKind = .loopNoTurnaround { didSet { persist() } }
    /// 0 = zurück zum Start; bis 1000 m darf das Ende vom Start entfernt sein.
    @Published var loopEndToleranceMeters: Double = 300 { didSet { persist() } }
    @Published var mapStyle: MapStyle = .standard { didSet { persist() } }

    init() {
        guard let data = defaults.data(forKey: storageKey),
              let stored = try? JSONDecoder().decode(StoredSettings.self, from: data) else {
            return
        }
        targetKm = min(30, max(1, stored.targetKm))
        maxElevationMeters = min(300, max(0, stored.maxElevationMeters))
        surface = SurfacePreset(rawValue: stored.surfaceRaw) ?? .unpavedPreferred
        // Alte Speicherung 0…1 wird beim ersten Start auf den Schalter migriert.
        avoidBusyRoads = min(1, max(0, stored.trafficAvoidance)) >= 0.5
        routeKind = RouteKind(rawValue: stored.routeKindRaw) ?? .loopNoTurnaround
        loopEndToleranceMeters = min(1000, max(0, stored.loopEndToleranceMeters))
        mapStyle = MapStyle(rawValue: stored.mapStyleRaw) ?? .standard
    }

    private func persist() {
        let stored = StoredSettings(
            targetKm: targetKm,
            maxElevationMeters: maxElevationMeters,
            surfaceRaw: surface.rawValue,
            trafficAvoidance: trafficAvoidance,
            routeKindRaw: routeKind.rawValue,
            loopEndToleranceMeters: loopEndToleranceMeters,
            mapStyleRaw: mapStyle.rawValue
        )
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
