import CoreLocation
import SwiftUI

/// Hauptbildschirm: Standort (bei jedem App-Start und vor jeder
/// Erzeugung frisch per GPS/fusioniert ermittelt, sonst Startpunkt per
/// Karte), Eingaben, Karten-Vorschau und Routen-Ergebnisse.
/// Antippen eines Ergebnisses öffnet Detailansicht mit Karte + Editor.
struct ContentView: View {
    @StateObject private var locationManager = LocationManager()
    @StateObject private var savedStore = SavedRoutesStore.shared
    @State private var targetKm: Double = 5.0
    @State private var maxElevationMeters: Double = 50
    @State private var surface: SurfacePreset = .unpavedPreferred
    @State private var trafficAvoidance: Double = 0.7
    @State private var routeKind: RouteKind = .loopNoTurnaround
    @State private var isGenerating = false
    @State private var isLocating = false
    @State private var results: [RouteCandidate] = []
    @State private var lastRequest: RouteRequest?
    @State private var startPoint: GeoPoint?
    @State private var startPointSource = ""
    @State private var showingStartPicker = false
    @State private var generateAfterPick = false
    @State private var hasRequestedInitialFix = false
    @State private var generationFailed = false

    private let wienFallback = GeoPoint(latitude: 48.218, longitude: 16.393)

    private var displayStart: GeoPoint? {
        startPoint ?? locationManager.lastFix?.point
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Standort") {
                    LaufMapView(
                        polyline: [],
                        userLocation: displayStart,
                        centerPoint: displayStart ?? wienFallback
                    )
                    .frame(height: 240)
                    .listRowInsets(EdgeInsets())

                    if isLocating {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("GPS wird ermittelt … im Gebäude kann es einen Moment dauern (grober Fix möglich).")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else if let startPoint, startPointSource.hasPrefix("Karte") {
                        Text(String(format: "Startpunkt per Karte gesetzt: %.5f, %.5f",
                                    startPoint.latitude, startPoint.longitude))
                            .font(.footnote)
                    } else if let fix = locationManager.lastFix {
                        let grob = fix.accuracyMeters > 65 ? " (grobe Ermittlung, z. B. Gebäude)" : ""
                        Text(String(format: "Standort: %.5f, %.5f (±%.0f m)%@",
                                    fix.point.latitude, fix.point.longitude, fix.accuracyMeters, grob))
                    } else {
                        Text("Noch kein Standort — bitte ermitteln oder auf der Karte wählen.")
                            .foregroundStyle(.secondary)
                    }

                    if locationManager.authorization == .denied
                        || locationManager.authorization == .restricted {
                        Text("Standort ist nicht freigegeben. Bitte in den iPhone-Einstellungen erlauben — oder den Startpunkt auf der Karte wählen.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }

                    HStack(spacing: 12) {
                        Button(isLocating ? "Ermittle …" : "Standort erneut ermitteln") {
                            Task { @MainActor in await acquireLocationAtStart() }
                        }
                        .disabled(isLocating)
                        Button("Startpunkt auf Karte wählen") {
                            showingStartPicker = true
                        }
                        .disabled(isGenerating)
                    }
                    if startPointSource.hasPrefix("Karte") {
                        Button("Manuellen Start verwerfen", role: .destructive) {
                            startPoint = nil
                            startPointSource = ""
                        }
                    }
                }
                Section("Dein Lauf") {
                    Stepper(value: $targetKm, in: 1...30, step: 0.5) {
                        Text("Distanz: \(targetKm, specifier: "%.1f") km")
                    }
                    Picker("Streckenart", selection: $routeKind) {
                        ForEach(RouteKind.allCases, id: \.self) { kind in
                            Text(kind.titleDE).tag(kind)
                        }
                    }
                    Text(routeKind.detailDE)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
                    Button {
                        generate()
                    } label: {
                        Text(isGenerating
                             ? "Erzeuge …"
                             : (routeKind == .loopNoTurnaround ? "3 Rundkurse erzeugen" : "3 Strecken erzeugen"))
                    }
                    .disabled(isGenerating || isLocating)
                    if generationFailed && !isGenerating {
                        Text("Keine passende Strecke gefunden — bitte Distanz, Streckenart oder Höhenbudget anpassen.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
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
                                Text(String(format: "Anstieg ~%.0f m · Spannweite ~%.0f m · %d Abbiegestellen · %@",
                                            candidate.elevationGainMeters, candidate.elevationRangeMeters,
                                            candidate.maneuvers.count,
                                            candidate.loopAnalysis.isSimpleLoop ? "echte Runde" : "Straßen wiederholen sich")
                                    + (candidate.elevationGainMeters <= maxElevationMeters
                                       && candidate.elevationRangeMeters <= maxElevationMeters
                                       ? "" : " · über Höhenbudget!"))
                                    .font(.footnote).foregroundStyle(.secondary)
                                if let shares = candidate.surfaceShares {
                                    let top = shares.sorted { $0.value > $1.value }.first
                                    Text("Oberfläche (Top): \(top?.key ?? "–") \(Int((top?.value ?? 0) * 100)) % · viel befahren: \(Int((candidate.busyRoadShare ?? 0) * 100)) %")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        results.remove(atOffsets: offsets)
                    }
                }
                if !savedStore.routes.isEmpty {
                    Section("Favoriten (offline)") {
                        ForEach(savedStore.routes) { saved in
                            let candidate = saved.toCandidate()
                            let req = RouteRequest(
                                start: saved.polyline.first ?? wienFallback,
                                targetDistanceMeters: saved.distanceMeters,
                                maxElevationGainMeters: maxElevationMeters,
                                maxElevationRangeMeters: maxElevationMeters,
                                surface: surface,
                                trafficAvoidance: trafficAvoidance,
                                routeKind: saved.routeKind
                            )
                            NavigationLink {
                                RouteDetailView(candidate: candidate, request: req)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(saved.name).font(.headline)
                                    Text(String(format: "%.2f km · Anstieg %.0f m · %@",
                                                saved.distanceMeters / 1000,
                                                saved.elevationGainMeters,
                                                saved.routeKind == .loopNoTurnaround ? "Runde" : "Wende"))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { savedStore.delete(at: $0) }
                    }
                }
                Section("Garmin Vivoactive 5") {
                    Text("Kurs an die Uhr folgt mit der Connect-IQ-App (M4). Datenformat: garmin/COURSE_FORMAT.md")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("RunningMaps")
            .onAppear { acquireAtStartIfNeeded() }
            .sheet(isPresented: $showingStartPicker) {
                StartPickerView(initialCenter: displayStart ?? wienFallback) { picked in
                    startPoint = picked
                    startPointSource = "Karte"
                    if generateAfterPick {
                        generateAfterPick = false
                        Task { @MainActor in await performGeneration(start: picked) }
                    }
                }
            }
        }
    }

    // MARK: - Standort-Ermittlung

    private func acquireAtStartIfNeeded() {
        guard !hasRequestedInitialFix else { return }
        hasRequestedInitialFix = true
        locationManager.refresh()
        Task { @MainActor in await acquireLocationAtStart() }
    }

    @MainActor
    private func acquireLocationAtStart() async {
        if let fix = await waitForUsableFix(timeout: 15) {
            startPoint = fix.point
            startPointSource = String(format: "GPS (±%.0f m)", fix.accuracyMeters)
        }
    }

    /// Wartet auf einen brauchbaren Fix: zuerst auf GPS-Genauigkeit
    /// (≤65 m, Rückkehr sofort), nach 10 s auch ein grober Fix (≤200 m,
    /// z. B. im Gebäude), spätestens nach `timeout` Sekunden. Bei
    /// verweigerter Berechtigung schnell abbrechen (→ Karten-Picker).
    @MainActor
    private func waitForUsableFix(
        goodAccuracyMeters: Double = 65,
        acceptableAccuracyMeters: Double = 200,
        timeout: TimeInterval = 20
    ) async -> LocationFix? {
        locationManager.refresh()
        isLocating = true
        defer { isLocating = false }

        let start = Date()
        var best: LocationFix?
        while Date().timeIntervalSince(start) < timeout {
            if let fix = locationManager.lastFix,
               fix.accuracyMeters >= 0,
               fix.timestamp >= start.addingTimeInterval(-5) {
                if best == nil || fix.accuracyMeters < best!.accuracyMeters {
                    best = fix
                }
                if fix.accuracyMeters <= goodAccuracyMeters {
                    return fix
                }
            }
            let elapsed = Date().timeIntervalSince(start)
            if elapsed >= 10, let candidate = best,
               candidate.accuracyMeters <= acceptableAccuracyMeters {
                return candidate
            }
            if elapsed >= 1.5,
               locationManager.authorization == .denied
               || locationManager.authorization == .restricted {
                if let candidate = best, candidate.accuracyMeters <= acceptableAccuracyMeters {
                    return candidate
                }
                return nil
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if let candidate = best, candidate.accuracyMeters <= acceptableAccuracyMeters {
            return candidate
        }
        return nil
    }

    // MARK: - Erzeugung

    /// Vor jeder Erzeugung zuerst den Standort frisch ermitteln.
    /// Schlägt das fehl, wird der manuelle Karten-Start genutzt —
    /// oder der Nutzer wird aufgefordert, den Startpunkt auf der
    /// Karte zu wählen (danach wird automatisch erzeugt).
    private func generate() {
        Task { @MainActor in
            if let fix = await waitForUsableFix() {
                startPoint = fix.point
                startPointSource = String(format: "GPS (±%.0f m)", fix.accuracyMeters)
                await performGeneration(start: fix.point)
            } else if let manual = startPoint, startPointSource.hasPrefix("Karte") {
                await performGeneration(start: manual)
            } else {
                generateAfterPick = true
                showingStartPicker = true
            }
        }
    }

    @MainActor
    private func performGeneration(start: GeoPoint) async {
        isGenerating = true
        defer { isGenerating = false }
        generationFailed = false
        let provider = OSRMRoutingProvider()
        let request = RouteRequest(
            start: start,
            targetDistanceMeters: targetKm * 1000,
            maxElevationGainMeters: maxElevationMeters,
            maxElevationRangeMeters: maxElevationMeters,
            surface: surface,
            trafficAvoidance: trafficAvoidance,
            routeKind: routeKind
        )
        lastRequest = request
        let generator = RouteGenerator(provider: provider)
        let scorer = RouteScorer(provider: provider)
        let loops = await generator.generateCandidates(for: request)
        var candidates: [RouteCandidate] = []
        for loop in loops { candidates.append(await scorer.score(polyline: loop, for: request)) }
        var ranked = scorer.ranked(candidates, for: request)

        // Höhenbudget und "echte Runde" sind Vorgaben, keine Wünsche:
        // Erfüllt kein Kandidat beides, werden automatisch weitere
        // Richtungen erzeugt und mitbewertet.
        let elevationOK: (RouteCandidate) -> Bool = {
            $0.elevationGainMeters <= request.maxElevationGainMeters
                && $0.elevationRangeMeters <= request.maxElevationRangeMeters
        }
        let needsMore = ranked.isEmpty
            || !ranked.contains(where: elevationOK)
            || (request.routeKind == .loopNoTurnaround
                && !ranked.contains { $0.loopAnalysis.isSimpleLoop })
        if needsMore {
            let extraHeadings: [Double] = request.routeKind == .loopNoTurnaround
                ? [30, 90, 150, 210, 270, 330]
                : [90, 210, 330]
            let extraLoops = await generator.generateCandidates(for: request, headings: extraHeadings)
            for loop in extraLoops { candidates.append(await scorer.score(polyline: loop, for: request)) }
            ranked = scorer.ranked(candidates, for: request)
        }
        results = ranked
        generationFailed = results.isEmpty
    }
}
