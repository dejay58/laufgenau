import Foundation

/// Ein geographischer Punkt (WGS84).
struct GeoPoint: Codable, Equatable {
    var latitude: Double
    var longitude: Double
}

/// Oberflächen-Präferenz des Nutzers (Preset aus PLAN.md §3).
enum SurfacePreset: String, CaseIterable, Codable {
    case pavedOnly          // nur befestigt (Asphalt/Pflaster)
    case gravelOnly         // nur Schotterweg (compacted/gravel)
    case unpavedPreferred   // unbefestigt/Waldweg bevorzugt
    case mixed              // neutral

    var titleDE: String {
        switch self {
        case .pavedOnly: return "Nur Straße (befestigt)"
        case .gravelOnly: return "Nur Schotterweg"
        case .unpavedPreferred: return "Unbefestigt bevorzugt"
        case .mixed: return "Gemischt"
        }
    }
}

/// Streckenart (Nutzerwahl): echte Runde ohne Wendepunkt — oder einfach
/// die Zielstrecke, notfalls mit Wende (hin und zurück).
enum RouteKind: String, CaseIterable {
    case loopNoTurnaround     // echte Runde: kein Kehren/Wenden unterwegs
    case simpleOutAndBack     // einfach Ziel-km, Wende erlaubt

    var titleDE: String {
        switch self {
        case .loopNoTurnaround: return "Echte Runde (ohne Wenden)"
        case .simpleOutAndBack: return "Einfach (Wende erlaubt)"
        }
    }

    var detailDE: String {
        switch self {
        case .loopNoTurnaround:
            return "Die Strecke führt im Kreis zurück zum Start — ohne Kehrtwendungen. Kandidaten mit Wendepunkt werden aussortiert."
        case .simpleOutAndBack:
            return "Es zählt nur die Gesamt-Distanz: hin und zurück (mit Wende am Umkehrpunkt), zusammen exakt deine Ziel-Kilometer."
        }
    }
}

/// Was der Nutzer möchte: Distanz + Höhengrenze + Präferenzen.
struct RouteRequest {
    var start: GeoPoint
    var targetDistanceMeters: Double          // z. B. 5_000
    var maxElevationGainMeters: Double        // Gesamtanstieg, z. B. 50
    var maxElevationRangeMeters: Double       // Höchster–tiefster Punkt, z. B. 50
    var surface: SurfacePreset
    var trafficAvoidance: Double              // 0 = egal, 1 = viel befahrene Straßen stark meiden (weich)
    var toleranceFraction: Double = 0.005     // ±0,5 % um die Zieldistanz
    var routeKind: RouteKind = .loopNoTurnaround

    var toleranceMeters: Double { targetDistanceMeters * toleranceFraction }
}

/// Ein Abbiegehinweis entlang der Route (für Stimme + Uhr).
struct Maneuver: Equatable {
    enum Kind: Int {                           // Codes = COURSE_FORMAT.md
        case straight = 0, left = 1, right = 2, sharpLeft = 3, sharpRight = 4, uTurn = 5, finish = 6
    }
    var pointIndex: Int                        // Index in der (vereinfachten) Routen-Polyline
    var distanceAlongMeters: Double            // Distanz ab Start
    var kind: Kind
    var instructionDE: String                  // z. B. "Links abbiegen"
}

/// Ergebnis einer erzeugten Rundstrecke mit allen Kennzahlen.
/// Surface/Verkehr sind optional: nil = (noch) keine Datenquelle —
/// die App zeigt dann ehrlich "unbekannt" statt zu schätzen (PROTOTYP_M0 #5).
struct RouteCandidate {
    var polyline: [GeoPoint]
    var distanceMeters: Double
    var elevationGainMeters: Double
    var elevationRangeMeters: Double
    var surfaceShares: [String: Double]?        // asphalt/compacted/dirt/unbekannt (0…1)
    var busyRoadShare: Double?                  // Anteil auf stark befahrenen Straßen (0…1)
    var maneuvers: [Maneuver]
    var routeKind: RouteKind = .loopNoTurnaround
    var loopAnalysis: LoopAnalysis = LoopAnalysis()

    /// Enthält die Strecke eine Kehrtwendung (≥150°)? Für die
    /// Auswahl "Echte Runde (ohne Wenden)" ist das das Ausschlusskriterium.
    var hasTurnaround: Bool {
        maneuvers.contains { $0.kind == .uTurn }
    }
}
