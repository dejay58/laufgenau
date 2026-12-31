import Foundation

/// Ein geographischer Punkt (WGS84).
struct GeoPoint: Codable, Equatable, Hashable, Sendable {
    var latitude: Double
    var longitude: Double
}

/// Oberflächen-Präferenz des Nutzers (Preset aus PLAN.md §3).
enum SurfacePreset: String, CaseIterable, Codable, Sendable {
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
/// Deutsche Klartext-Labels für die Oberflächenklassen, die Valhalla/Osmium
/// als rohe Tags liefert (`edge.surface`). Ohne diese Zuordnung stand in der
/// App „paved_smooth 62 %" — englisch und ohne Erklärung.
///
/// Die Klassen decken sich mit dem Tag `surface` aus OpenStreetMap.
func surfaceLabel(for key: String) -> String {
    switch key.lowercased() {
    case "paved_smooth", "paved", "asphalt", "concrete", "concrete:lanes":
        return key.lowercased() == "paved" ? "Asphalt/Beton" : "Asphalt glatt"
    case "paved_rough":
        return "Asphalt rau (Flickwerk)"
    case "compacted":
        return "wassergebundene Decke"
    case "fine_gravel":
        return "Feinschotter"
    case "gravel":
        return "Schotter"
    case "unpaved", "ground":
        return "unbefestigt"
    case "dirt", "earth":
        return "Erdweg"
    case "path", "trail":
        return "Pfad / Trampelpfad"
    case "grass", "grass_paver":
        return "Gras"
    case "sand":
        return "Sand"
    case "mud":
        return "Matsch"
    case "paving_stones", "sett", "cobblestone":
        return "Pflastersteine"
    case "wood", "woodchips":
        return "Holz / Hackschnitzel"
    case "impassable":
        return "unpassierbar"
    case "unknown", "unbekannt", "":
        return "unbekannt"
    default:
        // Unbekannte Klassen lesbar machen: Unterstriche zu Leerzeichen.
        return key.replacingOccurrences(of: "_", with: " ")
    }
}

enum RouteKind: String, CaseIterable, Sendable {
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
            return "Nur echte Rundkurse ohne Kehrtwendung und ohne wiederholte Straßen. Das Ende darf — je nach Einstellung — bis zu 1000 m vor dem Start liegen."
        case .simpleOutAndBack:
            return "Es zählt nur die Gesamt-Distanz: hin und zurück (mit Wende am Umkehrpunkt), zusammen exakt deine Ziel-Kilometer."
        }
    }
}

/// Eine von OSM/Valhalla erkannte Fahrbahnüberquerung entlang der Route.
/// Die Distanz wird ab Start angegeben; Koordinaten werden bewusst nicht
/// in Diagnose-Logs oder Favoriten dupliziert.
struct RouteCrossing: Codable, Equatable, Sendable {
    var distanceAlongMeters: Double
    var kindDE: String
    var detailDE: String
    var name: String?

    init(distanceAlongMeters: Double, kindDE: String, detailDE: String, name: String? = nil) {
        self.distanceAlongMeters = distanceAlongMeters
        self.kindDE = kindDE
        self.detailDE = detailDE
        self.name = name
    }
}

/// Was der Nutzer möchte: Distanz + Höhengrenze + Präferenzen.
struct RouteRequest: Sendable {
    var start: GeoPoint
    var targetDistanceMeters: Double          // z. B. 5_000
    var maxElevationGainMeters: Double        // Gesamtanstieg, z. B. 50
    var maxElevationRangeMeters: Double       // Höchster–tiefster Punkt, z. B. 50
    var surface: SurfacePreset
    /// Interner Kompatibilitätswert: 0 = aus, ab 0,5 = viel befahrene
    /// Straßen meiden. Die UI verwendet seit dem Schalter ausschließlich Bool.
    var trafficAvoidance: Double
    var avoidBusyRoads: Bool { trafficAvoidance >= 0.5 }
    /// Zielkorridor = 2 % der Zieldistanz, mindestens ±25 m, höchstens ±250 m.
    ///
    /// Bis 5 km bleibt es damit bei ±100 m („5 km exakt“). Bei 10 km und mehr
    /// wäre ein starrer 100-m-Deckel unrealistisch: Das Straßennetz springt in
    /// dieser Größenordnung um 300–800 m (Log 2026-12-30, Schönbrunn 10 km:
    /// geometrisch perfekte Runde mit 9824 m wurde nur wegen 175 m Abweichung
    /// verworfen). 2 % sind bei 10 km 200 m — sachlich derselbe Anspruch.
    var toleranceFraction: Double = 0.02
    var toleranceMeters: Double {
        min(250, max(25, targetDistanceMeters * toleranceFraction))
    }
    var routeKind: RouteKind = .loopNoTurnaround
    /// Korrelations-ID für die Diagnose; enthält keine geographischen Daten.
    var diagnosticID: String
    /// Zulässiger Abstand zwischen erstem und letztem Punkt bei einer Runde.
    /// 0 bedeutet: zurück zum Start; 300 erlaubt z. B. ein Ende 300 m davor.
    var loopEndToleranceMeters: Double = 0

    /// Kleine Routing-/GPS-Toleranz verhindert falsche Ablehnungen, wenn
    /// OSRM denselben Start- und Zielpunkt minimal unterschiedlich snapt.
    var effectiveLoopEndToleranceMeters: Double { max(loopEndToleranceMeters, 35) }

    /// Kleine Toleranz auf das Höhenbudget (Höhenunterschied).
    var elevationToleranceMeters: Double {
        max(10, 0.15 * maxElevationRangeMeters)
    }

    /// Entscheidend ist **nur der Höhenunterschied**: höchster minus tiefster
    /// Punkt. Die Summe aller Bergauf-Meter („Anstieg") wird angezeigt, aber
    /// nicht mehr als Grenze benutzt: Sie hängt an der Anzahl der Wellen und am
    /// Rauschen des Höhenmodells, nicht an der Steilheit der Runde. Log
    /// 2026-12-31: eine 9,9-km-Runde mit 38 m Höhenunterschied wurde verworfen,
    /// weil die *Summe* 51 m betrug.
    func elevationWithinBudget(_ candidate: RouteCandidate) -> Bool {
        guard candidate.hasElevationData else { return false }
        return candidate.elevationRangeMeters <= maxElevationRangeMeters
    }

    func elevationWithinTolerance(_ candidate: RouteCandidate) -> Bool {
        guard candidate.hasElevationData else { return false }
        return candidate.elevationRangeMeters <= maxElevationRangeMeters + elevationToleranceMeters
    }

    /// Weiche Obergrenze für den Endabstand. Der Wert aus den Einstellungen
    /// bleibt der Wunsch; wenn das Straßennetz keinen Schnitt zulässt, der
    /// beides erfüllt (Distanz **und** enger Rückweg), wird eine Runde mit
    /// längerem Rückweg trotzdem angeboten — die App zeigt den Endabstand an.
    ///
    /// Bei Endabstand 0 m („geschlossen") bleibt es streng: dort ist der
    /// geschlossene Ring die einzige sinnvolle Form.
    var relaxedLoopEndToleranceMeters: Double {
        // Entscheidend ist die *Nutzereinstellung*: `effectiveLoopEndToleranceMeters`
        // hat eine Untergrenze von 35 m, damit wäre „0 m" nicht mehr von
        // „kleiner Wert" zu unterscheiden.
        guard loopEndToleranceMeters > 0 else { return effectiveLoopEndToleranceMeters }
        let strict = effectiveLoopEndToleranceMeters
        return min(1200, max(strict * 1.6, strict + 150))
    }

    init(
        start: GeoPoint,
        targetDistanceMeters: Double,
        maxElevationGainMeters: Double,
        maxElevationRangeMeters: Double,
        surface: SurfacePreset,
        trafficAvoidance: Double,
        toleranceFraction: Double = 0.02,
        routeKind: RouteKind = .loopNoTurnaround,
        loopEndToleranceMeters: Double = 0,
        diagnosticID: String = UUID().uuidString
    ) {
        self.start = start
        self.targetDistanceMeters = targetDistanceMeters
        self.maxElevationGainMeters = maxElevationGainMeters
        self.maxElevationRangeMeters = maxElevationRangeMeters
        self.surface = surface
        self.trafficAvoidance = trafficAvoidance
        self.toleranceFraction = toleranceFraction
        self.routeKind = routeKind
        self.diagnosticID = diagnosticID
        self.loopEndToleranceMeters = loopEndToleranceMeters
    }
}

/// Ein Abbiegehinweis entlang der Route (für Stimme + Uhr).
struct Maneuver: Equatable, Sendable {
    enum Kind: Int, Sendable {                           // Codes = COURSE_FORMAT.md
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
struct RouteCandidate: Sendable {
    var polyline: [GeoPoint]
    var distanceMeters: Double
    var elevationGainMeters: Double
    var elevationRangeMeters: Double
    var surfaceShares: [String: Double]?        // asphalt/compacted/dirt/unbekannt (0…1)
    var busyRoadShare: Double?                  // Anteil auf stark befahrenen Straßen (0…1)
    var sideRoadShare: Double? = nil            // Anteil an Neben-/Fußwegen (0…1)
    /// nil = Trace-Daten nicht verfügbar; [] = geprüft, keine Überquerung erkannt.
    var crossings: [RouteCrossing]? = nil
    var maneuvers: [Maneuver]
    var routeKind: RouteKind = .loopNoTurnaround
    var loopAnalysis: LoopAnalysis = LoopAnalysis()

    /// Enthält die Strecke eine angesagte Kehrtwendung (≥150°)? Das dient der
    /// Anzeige und der Sprachansage. Als hartes Ausschlusskriterium für eine
    /// Runde gilt seit 2026-12-30 stattdessen der geometrisch gemessene
    /// Rücklauf (`loopAnalysis.retraceCount`), weil eine normal geschwungene
    /// Straße sonst fälschlich als „Wende“ gewertet wurde.
    var hasTurnaround: Bool {
        maneuvers.contains { $0.kind == .uTurn }
    }

    /// Läuft die Strecke auf demselben Weg zurück oder kreuzt sie sich selbst?
    var hasRetrace: Bool {
        loopAnalysis.retraceCount > 0 || loopAnalysis.selfIntersectionCount > 0
    }

    /// `RouteScorer` setzt bei fehlendem DEM beide Werte auf -1. Negative
    /// Werte sind daher nicht als „flach“ zu interpretieren.
    var hasElevationData: Bool {
        elevationGainMeters >= 0 && elevationRangeMeters >= 0
    }

    func hasTargetDistance(for request: RouteRequest) -> Bool {
        abs(distanceMeters - request.targetDistanceMeters) <= request.toleranceMeters
    }

    /// Strikte Prüfung für die Einstellung „Echte Runde“. Ein Kandidat mit
    /// Rücklauf, Selbstkreuzung oder zu großem Endabstand wird nicht als
    /// Runde angezeigt.
    func isValidLoop(for request: RouteRequest) -> Bool {
        guard routeKind == .loopNoTurnaround else { return true }
        guard loopAnalysis.isSimpleLoop else { return false }
        guard let first = polyline.first, let last = polyline.last else { return false }
        // Weiche Grenze: Lieber eine echte Runde mit etwas längerem Rückweg
        // zum Start als „keine Route". Die App zeigt den Endabstand an.
        return haversineMeters(first, last) <= request.relaxedLoopEndToleranceMeters
    }
}
