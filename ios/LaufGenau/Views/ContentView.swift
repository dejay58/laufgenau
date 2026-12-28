import SwiftUI

/// Eingabe + Erzeugung (M1/M2-Stand): Standort holen, 3 Rundkurse per
/// OSRM-Fußrouting erzeugen, mit Höhen & Manövern bewerten und ranken.
/// Die beste Route zeigt eine MapLibre-Karten-Vorschau; Antippen öffnet
/// die Detailansicht mit Karte + Editor (RouteDetailView).
struct ContentView: View {
    @StateObject private var locationManager = LocationManager()
    @State private var targetKm: Double = 5.0
    @State private var maxElevationMeters: Double = 50
    @State private var surface: SurfacePreset = .unpavedPreferred
    @State private var trafficAvoidance: Double = 0.7
    @State private var isGenerating = false
    @State private var results: [RouteCandidate] = []
    @State private var usedFallbackStart = false
    @State private var lastRequest: RouteRequest?

    var body: some View {
        NavigationStack {
            Form {
                Section("Standort") {
                    if let fix = locationManager.lastFix {
                        Text(String(format: "%.5f, %.5f (±%.0f m)",
                                    fix.point.latitude, fix.point.longitude, fix.accuracyMeters))
                    } else {
                        Text("Kein Standort — für den Simulator wird der Prater als Start genommen.")
                            .foregroundStyle(.secondary)
                    }
                    Button("Standort verwenden") {
                        locationManager.requestWhenInUseAuthorization()
                        locationManager.startUpdating()
                    }
                }
                Section("Dein Lauf") {
                    Stepper(value: $targetKm, in: 1...30, step: 0.5) {
                        Text("Distanz: \(targetKm, specifier: "%.1f") km")
                    }
                    Stepper(value: $maxElevationMeters, in: 0...300, step: 10) {
                        Text("Max. Höhenunterschied: \(Int(maxElevationMeters)) m")
                    }
                }
                Section("Untergrund") {
                    Picker("Oberfläche", selection: $surface) {
                        ForEach(SurfacePreset.allCases, id: \.self) { preset in
                            Text(preset.titleDE).tag(preset)
                        }
                    }
                    Text("Auswahl wirkt ab M2-Scoring (Surface-Datenquelle).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Verkehr") {
                    VStack(alignment: .leading) {
                        Text("Viel befahrene Straßen meiden: \(Int(trafficAvoidance * 100)) %")
                        Slider(value: $trafficAvoidance, in: 0...1)
                        Text("Weiche Präferenz — wird nur genutzt, wenn kein flacher Umweg existiert.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let best = results.first {
                    Section("Karte") {
                        LaufMapView(polyline: best.polyline)
                            .frame(height: 240)
                            .listRowInsets(EdgeInsets())
                    }
                }
                Section("Route erzeugen") {
                    Button(isGenerating ? "Erzeuge …" : "3 Rundkurse erzeugen") { generate() }
                        .disabled(isGenerating)
                    if usedFallbackStart && !results.isEmpty {
                        Text("Start war der Prater-Fallback (Simul/kein GPS).")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(Array(results.enumerated()), id: \.offset) { index, candidate in
                        NavigationLink {
                            if let request = lastRequest {
                                RouteDetailView(candidate: candidate, request: request)
                            } else {
                                RunView(candidate: candidate)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(format: "%d.  %.2f km  (Ziel %.1f km)",
                                            index + 1, candidate.distanceMeters / 1000, targetKm))
                                    .font(.headline)
                                Text(String(format: "Anstieg ~%.0f m · Spannweite ~%.0f m · %d Abbiegestellen",
                                            candidate.elevationGainMeters, candidate.elevationRangeMeters, candidate.maneuvers.count))
                                    .font(.footnote).foregroundStyle(.secondary)
                                if let shares = candidate.surfaceShares {
                                    let top = shares.sorted { $0.value > $1.value }.first
                                    Text("Oberfläche (Top): \(top?.key ?? "–") \(Int((top?.value ?? 0) * 100)) % · viel befahren: \(Int((candidate.busyRoadShare ?? 0) * 100)) %")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section("Garmin Vivoactive 5") {
                    Text("Kurs an die Uhr folgt mit der Connect-IQ-App (M4). Datenformat: garmin/COURSE_FORMAT.md")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("LaufGenau")
        }
    }

    private func generate() {
        Task { @MainActor in
            isGenerating = true
            defer { isGenerating = false }
            let provider = OSRMRoutingProvider()
            let fallback = GeoPoint(latitude: 48.218, longitude: 16.393) // Prater (Test)
            usedFallbackStart = locationManager.lastFix == nil
            let start = locationManager.lastFix?.point ?? fallback
            let request = RouteRequest(
                start: start,
                targetDistanceMeters: targetKm * 1000,
                maxElevationGainMeters: maxElevationMeters,
                maxElevationRangeMeters: maxElevationMeters,
                surface: surface,
                trafficAvoidance: trafficAvoidance
            )
            let generator = RouteGenerator(provider: provider)
            let loops = await generator.generateCandidates(for: request)
            let scorer = RouteScorer(provider: provider)
            var candidates: [RouteCandidate] = []
            for loop in loops { candidates.append(await scorer.score(polyline: loop, for: request)) }
            results = scorer.ranked(candidates, for: request)
        }
    }
}
