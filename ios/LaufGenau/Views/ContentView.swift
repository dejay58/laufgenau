import CoreLocation
import SwiftUI

/// Hauptbildschirm: Standort (bei jedem App-Start und vor jeder
/// Erzeugung frisch per GPS/fusioniert ermittelt, sonst Startpunkt per
/// Karte), Eingaben, Karten-Vorschau und Routen-Ergebnisse.
/// Antippen eines Ergebnisses öffnet Detailansicht mit Karte + Editor.
struct ContentView: View {
    @StateObject private var locationManager = LocationManager()
    @StateObject private var savedStore = SavedRoutesStore.shared
    @StateObject private var settingsStore = AppSettingsStore.shared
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
                    Stepper(value: $settingsStore.targetKm, in: 1...30, step: 0.5) {
                        Text("Distanz: \(settingsStore.targetKm, specifier: "%.1f") km")
                    }
                    Picker("Streckenart", selection: $settingsStore.routeKind) {
                        ForEach(RouteKind.allCases, id: \.self) { kind in
                            Text(kind.titleDE).tag(kind)
                        }
                    }
                    Text(settingsStore.routeKind.detailDE)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Stepper(value: $settingsStore.maxElevationMeters, in: 0...300, step: 10) {
                        Text("Max. Höhenunterschied: \(Int(settingsStore.maxElevationMeters)) m")
                    }
                    if settingsStore.routeKind == .loopNoTurnaround {
                        Picker("Endabstand zum Start", selection: $settingsStore.loopEndToleranceMeters) {
                            ForEach(0...10, id: \.self) { index in
                                let meters = Double(index * 100)
                                Text("\(Int(meters)) m").tag(meters)
                            }
                        }
                        Text("0 m = zurück zum Start. Bei einem größeren Wert darf die Runde bis zu diesem Abstand vor dem Start enden.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Untergrund") {
                    Picker("Oberfläche", selection: $settingsStore.surface) {
                        ForEach(SurfacePreset.allCases, id: \.self) { preset in
                            Text(preset.titleDE).tag(preset)
                        }
                    }
                    Text("Oberfläche und Verkehr fließen in die Bewertung der Route ein.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Verkehr") {
                    VStack(alignment: .leading) {
                        Text("Viel befahrene Straßen meiden: \(Int(settingsStore.trafficAvoidance * 100)) %")
                        Slider(value: $settingsStore.trafficAvoidance, in: 0...1)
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
                             : (settingsStore.routeKind == .loopNoTurnaround ? "3 Rundkurse erzeugen" : "3 Strecken erzeugen"))
                    }
                    .disabled(isGenerating || isLocating)
                    if generationFailed && !isGenerating {
                        Text(settingsStore.routeKind == .loopNoTurnaround
                             ? "Keine passende echte Runde gefunden. Prüfe Startpunkt, Distanz, Endabstand und Höhenbudget (Höhen Daten können auch fehlen)."
                             : "Keine passende Strecke innerhalb des Höhenbudgets gefunden — bitte Einstellungen anpassen oder Höhen Daten erneut laden.")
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
                                            index + 1, candidate.distanceMeters / 1000, settingsStore.targetKm))
                                    .font(.headline)
                                let loopValid = lastRequest.map { candidate.isValidLoop(for: $0) }
                                    ?? candidate.loopAnalysis.isSimpleLoop
                                let kindText = candidate.routeKind == .loopNoTurnaround
                                    ? (loopValid ? "echte Runde" : "Runde ungültig")
                                    : "Wende erlaubt"
                                let elevationText = candidate.hasElevationData
                                    ? String(format: "Anstieg ~%.0f m · Spannweite ~%.0f m",
                                             candidate.elevationGainMeters, candidate.elevationRangeMeters)
                                    : "Höhen Daten nicht verfügbar"
                                let elevationWarning = candidate.hasElevationData
                                    && (candidate.elevationGainMeters > settingsStore.maxElevationMeters
                                        || candidate.elevationRangeMeters > settingsStore.maxElevationMeters)
                                    ? " · über Höhenbudget!" : ""
                                Text("\(elevationText) · \(candidate.maneuvers.count) Abbiegestellen · \(kindText)\(elevationWarning)")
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
                                maxElevationGainMeters: settingsStore.maxElevationMeters,
                                maxElevationRangeMeters: settingsStore.maxElevationMeters,
                                surface: settingsStore.surface,
                                trafficAvoidance: settingsStore.trafficAvoidance,
                                routeKind: saved.routeKind,
                                loopEndToleranceMeters: settingsStore.loopEndToleranceMeters
                            )
                            let elevationText = saved.elevationGainMeters >= 0
                                ? String(format: "Anstieg %.0f m", saved.elevationGainMeters)
                                : "Höhen unbekannt"
                            NavigationLink {
                                RouteDetailView(candidate: candidate, request: req)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(saved.name).font(.headline)
                                    Text(String(format: "%.2f km · %@ · %@",
                                                saved.distanceMeters / 1000,
                                                elevationText,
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
            targetDistanceMeters: settingsStore.targetKm * 1000,
            maxElevationGainMeters: settingsStore.maxElevationMeters,
            maxElevationRangeMeters: settingsStore.maxElevationMeters,
            surface: settingsStore.surface,
            trafficAvoidance: settingsStore.trafficAvoidance,
            routeKind: settingsStore.routeKind,
            loopEndToleranceMeters: settingsStore.loopEndToleranceMeters
        )
        lastRequest = request
        let generator = RouteGenerator(provider: provider)
        let scorer = RouteScorer(provider: provider)

        // Zuerst nur die drei distanzmäßig besten, geometrisch gültigen
        // Kandidaten vollständig bewerten. So entfallen viele DEM- und
        // Trace-Attribute-Aufrufe für offensichtlich ungeeignete Routen.
        let initialLoops = await generator.generateCandidates(for: request)
        var candidates = await scoreLoops(initialLoops, for: request, with: scorer)
        var ranked = validCandidates(scorer.ranked(candidates, for: request), for: request)

        let elevationOK: (RouteCandidate) -> Bool = {
            $0.hasElevationData
                && $0.elevationGainMeters <= request.maxElevationGainMeters
                && $0.elevationRangeMeters <= request.maxElevationRangeMeters
        }
        // Höhe und echte Runde sind harte Vorgaben. Fehlt beides in der
        // ersten Auswahl, werden gezielt weitere Richtungen gesucht.
        let needsMore = ranked.count < 3 || !ranked.contains(where: elevationOK)
        if request.routeKind == .loopNoTurnaround {
            // Bis zu zwei weitere, jeweils parallele Richtungsbatches.
            // Abgebrochen wird so früh wie möglich, sobald drei gültige
            // Runden mit eingehaltenem Höhenbudget vorliegen.
            for extraHeadings in [[60.0, 180, 300], [30.0, 210, 330]] {
                if ranked.count >= 3 && ranked.contains(where: elevationOK) { break }
                let extraLoops = await generator.generateCandidates(for: request, headings: extraHeadings)
                candidates.append(contentsOf: await scoreLoops(extraLoops, for: request, with: scorer))
                ranked = validCandidates(scorer.ranked(candidates, for: request), for: request)
            }
        } else if needsMore {
            let extraLoops = await generator.generateCandidates(for: request, headings: [90, 210, 330])
            candidates.append(contentsOf: await scoreLoops(extraLoops, for: request, with: scorer))
            ranked = validCandidates(scorer.ranked(candidates, for: request), for: request)
        }
        // Über dem Budget oder ohne Höhen Daten wird nicht als passende
        // Route angezeigt. Die Suche versucht vorher weitere Richtungen.
        results = Array(ranked.filter(elevationOK).prefix(3))
        generationFailed = results.isEmpty
    }

    /// Bewertet höchstens drei Kandidaten, sortiert nach Distanzfehler.
    private func scoreLoops(
        _ loops: [[GeoPoint]],
        for request: RouteRequest,
        with scorer: RouteScorer
    ) async -> [RouteCandidate] {
        let selected = Array(loops.sorted {
            abs(polylineLengthMeters($0) - request.targetDistanceMeters)
                < abs(polylineLengthMeters($1) - request.targetDistanceMeters)
        }.prefix(3))
        switch selected.count {
        case 0:
            return []
        case 1:
            return [await scorer.score(polyline: selected[0], for: request)]
        case 2:
            async let first = scorer.score(polyline: selected[0], for: request)
            async let second = scorer.score(polyline: selected[1], for: request)
            return [await first, await second]
        default:
            async let first = scorer.score(polyline: selected[0], for: request)
            async let second = scorer.score(polyline: selected[1], for: request)
            async let third = scorer.score(polyline: selected[2], for: request)
            return [await first, await second, await third]
        }
    }

    /// Bei „Echte Runde“ werden ungültige Kandidaten vollständig entfernt,
    /// nicht nur weiter unten in der Liste sortiert.
    private func validCandidates(_ candidates: [RouteCandidate], for request: RouteRequest) -> [RouteCandidate] {
        guard request.routeKind == .loopNoTurnaround else { return candidates }
        return candidates.filter { $0.isValidLoop(for: request) }
    }
}
