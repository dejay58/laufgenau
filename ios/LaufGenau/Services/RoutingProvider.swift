import Foundation

/// Explizite Routing-Implementierung für Diagnosen und Fallbacks.
/// `automatic` behält das bisherige Provider-Verhalten bei.
enum RoutingFlavor: String, Sendable {
    case automatic
    case osrm
    case osrmContinueStraight
    case valhalla
}

/// Routing-Schnittstelle (async — echte APIs sind Netzwerk-Calls).
/// Dahinter später austauschbar: OSRM-Fuß (public, Default in M2),
/// Valhalla-Public, OpenRouteService, eigener Server (ADR-001).
protocol RoutingProvider: Sendable {
    /// Route durch die Wegpunkte (snap-to-path) → Straßen-Polyline.
    func route(through waypoints: [GeoPoint]) async throws -> [GeoPoint]

    /// Bei Rundkursen können Zwischeneckpunkte als `through` statt als
    /// Breakpoint übergeben werden. Der Standard implementiert den alten
    /// Weg, damit bestehende Provider und Tests unverändert funktionieren.
    func route(through waypoints: [GeoPoint], throughIntermediate: Bool) async throws -> [GeoPoint]

    /// Optionale explizite Implementierungswahl. Provider ohne diese
    /// Erweiterung verwenden weiterhin ihre bisherige Standardroute.
    func route(
        through waypoints: [GeoPoint],
        throughIntermediate: Bool,
        flavor: RoutingFlavor
    ) async throws -> [GeoPoint]

    /// Höhenprofil (DEM) entlang der Polyline, m pro Punkt (gleiche Länge).
    func elevations(along polyline: [GeoPoint]) async throws -> [Double]
}

extension RoutingProvider {
    func route(through waypoints: [GeoPoint], throughIntermediate: Bool) async throws -> [GeoPoint] {
        try await route(through: waypoints)
    }

    func route(
        through waypoints: [GeoPoint],
        throughIntermediate: Bool,
        flavor: RoutingFlavor
    ) async throws -> [GeoPoint] {
        try await route(through: waypoints, throughIntermediate: throughIntermediate)
    }
}

// MARK: - Distanz- & Richtungs-Utilities (rein, testbar)

/// Haversine-Distanz in Metern.
func haversineMeters(_ a: GeoPoint, _ b: GeoPoint) -> Double {
    let earthRadius = 6_371_000.0
    let dLat = (b.latitude - a.latitude) * .pi / 180
    let dLon = (b.longitude - a.longitude) * .pi / 180
    let lat1 = a.latitude * .pi / 180
    let lat2 = b.latitude * .pi / 180
    let h = sin(dLat / 2) * sin(dLat / 2)
        + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
    return 2 * earthRadius * asin(min(1, sqrt(h)))
}

/// Gesamtlänge einer Polyline in Metern.
func polylineLengthMeters(_ points: [GeoPoint]) -> Double {
    guard points.count > 1 else { return 0 }
    var total = 0.0
    for i in 1..<points.count { total += haversineMeters(points[i - 1], points[i]) }
    return total
}

/// Kurs (0…360°, 0 = Nord, Uhrzeigersinn) von a nach b.
func bearingDegrees(from a: GeoPoint, to b: GeoPoint) -> Double {
    let dLon = (b.longitude - a.longitude) * .pi / 180
    let lat1 = a.latitude * .pi / 180
    let lat2 = b.latitude * .pi / 180
    let y = sin(dLon) * cos(lat2)
    let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
    let deg = atan2(y, x) * 180 / .pi
    return deg < 0 ? deg + 360 : deg
}

/// Kürzeste Winkel-Differenz b−a in (−180, +180]. Positiv = Rechtskurve.
func turnAngleDegrees(from a: Double, to b: Double) -> Double {
    var d = (b - a).truncatingRemainder(dividingBy: 360)
    if d > 180 { d -= 360 }
    if d < -180 { d += 360 }
    return d
}

// MARK: - Höhen-Statistik (M0-Prototyp-Erkenntnis: DEM-Rauschen glätten!)

enum ElevationStats {
    /// Gesamtanstieg & Spannweite aus (rohen) DEM-Höhen.
    /// Wichtig (docs/PROTOTYP_M0.md): Rohwerte blähen den Anstieg durch
    /// DEM-Rauschen massiv auf (flacher Prater: ~100 m roh!). Darum:
    /// 5-Punkt-Mittel glätten + nur Anstiege oberhalb einer
    /// Rauschschwelle zählen. `sampleSpacingMeters` ≈ Abstand der Samples.
    static func gainAndRange(heights: [Double], sampleSpacingMeters: Double = 25) -> (gain: Double, range: Double) {
        guard heights.count > 1 else { return (0, heights.first == nil ? 0 : 0) }
        let smoothed = heights.enumerated().map { index, _ in
            let lo = max(0, index - 2), hi = min(heights.count, index + 3)
            let slice = heights[lo..<hi]
            return slice.reduce(0, +) / Double(slice.count)
        }
        let range = (smoothed.max() ?? 0) - (smoothed.min() ?? 0)
        // Rauschschwelle: Höhenänderungen < ~0,4 m pro Sample ignorieren.
        let threshold = max(0.4, sampleSpacingMeters * 0.01)
        var gain = 0.0
        for i in 1..<smoothed.count {
            let delta = smoothed[i] - smoothed[i - 1]
            if delta > threshold { gain += delta }
        }
        return (gain, range)
    }

    /// Polyline auf ~`stepMeters` resampeln (für Höhen-Abtastung).
    static func resampled(_ points: [GeoPoint], stepMeters: Double = 25) -> [GeoPoint] {
        guard let first = points.first else { return [] }
        var result = [first]
        var accumulated = 0.0
        for i in 1..<points.count {
            accumulated += haversineMeters(points[i - 1], points[i])
            if accumulated >= stepMeters {
                result.append(points[i]); accumulated = 0
            }
        }
        if let last = points.last, result.last != last { result.append(last) }
        return result
    }
}
