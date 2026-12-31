import CoreLocation
import Foundation
import SwiftUI

/// Hauptbildschirm: Standort (bei jedem App-Start und vor jeder
/// Erzeugung frisch per GPS/fusioniert ermittelt, sonst Startpunkt per
/// Karte), Eingaben, Karten-Vorschau und Routen-Ergebnisse.
/// Antippen eines Ergebnisses öffnet Detailansicht mit Karte + Editor.
struct ContentView: View {
    @StateObject private var locationManager = LocationManager()
    @StateObject private var savedStore = SavedRoutesStore.shared
    @StateObject private var settingsStore = AppSettingsStore.shared
    @StateObject private var diagnosticSettings = DiagnosticSettingsStore.shared
    @State private var isGenerating = false
    @State private var isUploadingLogs = false
    @State private var showingDiagnosticSettings = false
    @State private var uploadStatus = ""
    @State private var automaticUploadTimer: Timer?
    @State private var lastDiagnosticSummary = ""
    @State private var isLocating = false
    @State private var results: [RouteCandidate] = []
    @State private var lastRequest: RouteRequest?
    @State private var startPoint: GeoPoint?
    @State private var startPointSource = ""
    @State private var showingStartPicker = false
    @State private var generateAfterPick = false
    @State private var hasRequestedInitialFix = false
    @State private var generationFailed = false
    @State private var elevationNotice: String?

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
                    Text("Höhenunterschied = höchster minus tiefster Punkt der Runde. Der Anstieg (Summe aller Bergauf-Meter) wird nur angezeigt, nicht begrenzt.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if settingsStore.routeKind == .loopNoTurnaround {
                        Picker("Distanz zum Startpunkt", selection: $settingsStore.loopEndToleranceMeters) {
                            ForEach(0...10, id: \.self) { index in
                                let meters = Double(index * 100)
                                Text("max. \(Int(meters)) Meter").tag(meters)
                            }
                        }
                        Text("Maximaler Abstand zum Startpunkt: max. \(Int(settingsStore.loopEndToleranceMeters)) Meter. 0 Meter = zurück zum Start.")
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
                    Toggle("Viel befahrene Straßen meiden", isOn: $settingsStore.avoidBusyRoads)
                    Text("Wenn möglich werden Seiten-, Wohn- und Fußwege gegenüber Hauptstraßen bevorzugt. Die Distanz- und Höhengrenzen bleiben dabei unverändert.")
                        .font(.footnote).foregroundStyle(.secondary)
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
                             ? "Keine passende echte Runde gefunden. Tipp: Endabstand auf 300 m stellen (kleine Werte lassen kaum Spielraum), Höhenbudget erhöhen oder einen anderen Startpunkt wählen."
                             : "Keine passende Strecke im Zielkorridor (±2 %) und Höhenbudget gefunden — bitte Einstellungen anpassen oder Höhen-Daten erneut laden.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if let notice = elevationNotice, !results.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "mountain.2")
                                .foregroundStyle(.orange)
                            Text(notice)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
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
                                let targetDistance = lastRequest?.targetDistanceMeters
                                    ?? settingsStore.targetKm * 1000
                                let distanceError = abs(candidate.distanceMeters - targetDistance)
                                let distanceTolerance = lastRequest?.toleranceMeters
                                    ?? min(100, max(25, targetDistance * 0.02))
                                let distanceWarning = distanceError > distanceTolerance
                                    ? String(format: " · Abweichung %.0f m", distanceError) : ""
                                Text(String(format: "%d.  %.2f km  (Ziel %.1f km)%@",
                                            index + 1, candidate.distanceMeters / 1000,
                                            targetDistance / 1000, distanceWarning))
                                    .font(.headline)
                                let loopValid = lastRequest.map { candidate.isValidLoop(for: $0) }
                                    ?? candidate.loopAnalysis.isSimpleLoop
                                let gapText: String = {
                                    guard candidate.routeKind == .loopNoTurnaround,
                                          candidate.polyline.count > 1 else { return "" }
                                    let gap = haversineMeters(candidate.polyline[0],
                                                              candidate.polyline[candidate.polyline.count - 1])
                                    return gap < 25 ? " · Ende am Start"
                                                    : String(format: " · Ende %.0f m vor dem Start", gap)
                                }()
                                let kindText = candidate.routeKind == .loopNoTurnaround
                                    ? (loopValid ? "echte Runde\(gapText)" : "Runde ungültig")
                                    : "Wende erlaubt"
                                let elevationText = candidate.hasElevationData
                                    ? String(format: "Anstieg ~%.0f m · Höhenunterschied ~%.0f m",
                                             candidate.elevationGainMeters, candidate.elevationRangeMeters)
                                    : "Höhen Daten nicht verfügbar"
                                let elevationWarning = candidate.hasElevationData
                                    && candidate.elevationRangeMeters > settingsStore.maxElevationMeters
                                    ? " · über Höhenbudget!" : ""
                                let crossingText = candidate.crossings.map { "\($0.count) Überquerungen" }
                                    ?? "Überquerungen unbekannt"
                                Text("\(elevationText) · \(candidate.maneuvers.count) Abbiegestellen · \(crossingText) · \(kindText)\(elevationWarning)")
                                    .font(.footnote).foregroundStyle(.secondary)
                                if let shares = candidate.surfaceShares {
                                    let top = shares.sorted { $0.value > $1.value }.first
                                    let sideText = candidate.sideRoadShare.map {
                                        " · Neben-/Fußwege: \(Int($0 * 100)) %"
                                    } ?? ""
                                    Text("Untergrund: überwiegend \(surfaceLabel(for: top?.key ?? "unknown")) \(Int((top?.value ?? 0) * 100)) % · Autostraßen: \(Int((candidate.busyRoadShare ?? 0) * 100)) %\(sideText)")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        results.remove(atOffsets: offsets)
                    }
                }
                Section("Diagnose & Logs") {
                    if !lastDiagnosticSummary.isEmpty {
                        Text(lastDiagnosticSummary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Button(isUploadingLogs ? "Upload läuft …" : "Logs jetzt hochladen") {
                            // Nur der Upload wird ausgelöst. Das Settings-Sheet bleibt
                            // ausschließlich dem separaten FTP-Button vorbehalten.
                            Task { @MainActor in
                                await uploadLogs(reason: "manual")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isUploadingLogs)
                        Button("FTP-Einstellungen") {
                            showingDiagnosticSettings = true
                        }
                        .buttonStyle(.bordered)
                    }
                    Text("Letzter erfolgreicher Upload: \(diagnosticSettings.lastSuccessfulUploadText)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if !uploadStatus.isEmpty {
                        Text(uploadStatus)
                            .font(.footnote)
                            .foregroundStyle(isUploadingLogs ? Color.secondary : Color.accentColor)
                    }
                    Text("Lokale JSONL-Logs ohne Koordinaten oder Zugangsdaten. Automatischer Upload: \(diagnosticSettings.automaticUpload ? "alle \(diagnosticSettings.intervalMinutes) Min." : "aus").")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
            .onAppear {
                acquireAtStartIfNeeded()
                scheduleAutomaticUpload()
            }
            .onDisappear {
                automaticUploadTimer?.invalidate()
            }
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
            .sheet(isPresented: $showingDiagnosticSettings) {
                DiagnosticSettingsView(store: diagnosticSettings) {
                    showingDiagnosticSettings = false
                    scheduleAutomaticUpload()
                    uploadStatus = "FTP-Einstellungen gespeichert."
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
        let provider = OSRMRoutingProvider(
            preferSideRoads: true,
            avoidBusyRoads: settingsStore.avoidBusyRoads
        )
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
        let diagnostics = RouteDiagnostics(requestID: request.diagnosticID)
        diagnostics.record(.generation, "generation_started", fields: [
            "route_kind": request.routeKind.rawValue,
            "target_m": String(format: "%.2f", request.targetDistanceMeters),
            "tolerance_m": String(format: "%.2f", request.toleranceMeters),
            "max_gain_m": String(format: "%.2f", request.maxElevationGainMeters),
            "max_range_m": String(format: "%.2f", request.maxElevationRangeMeters),
            "end_gap_limit_m": String(format: "%.2f", request.loopEndToleranceMeters)
        ])
        var generator = RouteGenerator(provider: provider)
        // OSRM ist für Ring-Rundkurse der schnellste und zuverlässigste
        // Erstversuch (0,3–0,5 s pro Aufruf). Valhalla bleibt als zweiter
        // Dienst in Reserve und wird nur genutzt, wenn OSRM keine gültige
        // Runde liefert. Die harte Geometrieprüfung entscheidet anschließend.
        generator.loopRoutingFlavors = [.osrm, .valhalla]
        generator.diagnostics = diagnostics
        var scorer = RouteScorer(provider: provider)
        scorer.diagnostics = diagnostics

        // Zuerst nur die drei distanzmäßig besten, geometrisch gültigen
        // Kandidaten vollständig bewerten. So entfallen viele DEM- und
        // Trace-Attribute-Aufrufe für offensichtlich ungeeignete Routen.
        let searchBegan = Date()
        let initialLoops = await generator.generateCandidates(for: request)
        var candidates = await scoreLoops(initialLoops, for: request, with: scorer, diagnostics: diagnostics)
        var ranked = validCandidates(scorer.ranked(candidates, for: request), for: request, diagnostics: diagnostics)

        // Nur der Höhenunterschied (höchster − tiefster Punkt) zählt.
        let elevationOK: (RouteCandidate) -> Bool = { request.elevationWithinBudget($0) }
        // Höhe und echte Runde sind harte Vorgaben. Fehlt beides in der
        // ersten Auswahl, werden gezielt weitere Richtungen gesucht.
        let needsMore = ranked.count < 3 || !ranked.contains(where: elevationOK)
        if request.routeKind == .loopNoTurnaround {
            // Bis zu zwei weitere, jeweils parallele Richtungsbatches.
            // Abgebrochen wird so früh wie möglich, sobald drei gültige
            // Runden mit eingehaltenem Höhenbudget vorliegen.
            for extraHeadings in [[60.0, 180, 300], [30.0, 210, 330]] {
                if ranked.count >= 3 && ranked.contains(where: elevationOK) { break }
                // Gesamtbudget im Blick behalten: Nachbatches bekommen nur den
                // Rest der 35 s, damit ein Startvorgang nie im Leeren hängt.
                let elapsed = Date().timeIntervalSince(searchBegan)
                if elapsed > 35 { break }
                generator.loopSearchTimeout = max(6, 35 - elapsed)
                let extraLoops = await generator.generateCandidates(for: request, headings: extraHeadings)
                candidates.append(contentsOf: await scoreLoops(extraLoops, for: request, with: scorer, diagnostics: diagnostics))
                ranked = validCandidates(scorer.ranked(candidates, for: request), for: request, diagnostics: diagnostics)
            }
        } else if needsMore {
            let extraLoops = await generator.generateCandidates(for: request, headings: [90, 210, 330])
            candidates.append(contentsOf: await scoreLoops(extraLoops, for: request, with: scorer, diagnostics: diagnostics))
            ranked = validCandidates(scorer.ranked(candidates, for: request), for: request, diagnostics: diagnostics)
        }
        // Die finale Filterung wird separat protokolliert. So ist erkennbar,
        // ob ein Kandidat bereits im Generator oder erst hier verworfen wird.
        for candidate in ranked {
            let distanceError = abs(candidate.distanceMeters - request.targetDistanceMeters)
            if distanceError > request.toleranceMeters {
                diagnostics.record(.distance, "final_distance_outside_tolerance", fields: [
                    "length_m": String(format: "%.2f", candidate.distanceMeters),
                    "target_m": String(format: "%.2f", request.targetDistanceMeters),
                    "error_m": String(format: "%.2f", distanceError),
                    "tolerance_m": String(format: "%.2f", request.toleranceMeters)
                ])
            }
            if !candidate.hasElevationData {
                diagnostics.record(.elevation, "final_elevation_missing", fields: [
                    "reason": "height_data_unavailable"
                ])
            } else if candidate.elevationGainMeters > request.maxElevationGainMeters
                        || candidate.elevationRangeMeters > request.maxElevationRangeMeters {
                diagnostics.record(.elevation, "final_elevation_over_budget", fields: [
                    "gain_m": String(format: "%.2f", candidate.elevationGainMeters),
                    "range_m": String(format: "%.2f", candidate.elevationRangeMeters),
                    "max_gain_m": String(format: "%.2f", request.maxElevationGainMeters),
                    "max_range_m": String(format: "%.2f", request.maxElevationRangeMeters)
                ])
            }
        }
        // Auswahl in drei Stufen — „keine Route" ist das letzte Mittel:
        // 1. innerhalb des Höhenbudgets,
        // 2. innerhalb Budget + Toleranz (DEM-Rauschen, 1–2 m Überschreitung),
        // 3. notfalls die flachste gefundene Runde mit sichtbarem Hinweis.
        let usable = ranked.filter { $0.hasTargetDistance(for: request) }
        let withinBudget = usable.filter(elevationOK)
        elevationNotice = nil
        if !withinBudget.isEmpty {
            results = Array(withinBudget.prefix(3))
        } else {
            let tolerance = request.elevationToleranceMeters
            let withinTolerance = usable.filter { request.elevationWithinTolerance($0) }
            if !withinTolerance.isEmpty {
                results = Array(withinTolerance.prefix(3))
                elevationNotice = String(
                    format: "Keine Runde unter %.0f m Höhenunterschied gefunden. Die flachste gefundene Runde liegt bei %.0f m (Toleranz %.0f m).",
                    request.maxElevationRangeMeters,
                    withinTolerance[0].elevationRangeMeters,
                    tolerance
                )
                diagnostics.record(.elevation, "elevation_tolerance_used", fields: [
                    "count": String(withinTolerance.count),
                    "tolerance_m": String(format: "%.2f", tolerance),
                    "best_gain_m": String(format: "%.2f", withinTolerance[0].elevationGainMeters),
                    "best_range_m": String(format: "%.2f", withinTolerance[0].elevationRangeMeters)
                ])
            } else {
                // Flachste Kandidaten zuerst — die Liste zeigt „über Höhenbudget".
                let flattest = usable.filter { $0.hasElevationData }.sorted {
                    ($0.elevationGainMeters + $0.elevationRangeMeters)
                        < ($1.elevationGainMeters + $1.elevationRangeMeters)
                }
                results = Array(flattest.prefix(2))
                if let first = flattest.first {
                    elevationNotice = String(
                        format: "In dieser Gegend gibt es keine Runde unter %.0f m Höhenunterschied (höchster minus tiefster Punkt). Die flachste gefundene Runde hat %.0f m — sie wird trotzdem angeboten.",
                        request.maxElevationRangeMeters,
                        first.elevationRangeMeters
                    )
                    diagnostics.record(.elevation, "elevation_relaxed_used", fields: [
                        "count": String(flattest.count),
                        "gain_m": String(format: "%.2f", first.elevationGainMeters),
                        "range_m": String(format: "%.2f", first.elevationRangeMeters),
                        "max_gain_m": String(format: "%.2f", request.maxElevationGainMeters)
                    ])
                }
            }
        }
        generationFailed = results.isEmpty
        let summary = makeDiagnosticSummary(diagnostics, resultCount: results.count)
        lastDiagnosticSummary = summary
        diagnostics.record(.generation, "generation_finished", fields: [
            "results": String(results.count),
            "failed": generationFailed ? "true" : "false",
            "summary": summary
        ])
        if diagnosticSettings.automaticUpload {
            Task { @MainActor in
                await uploadLogs(reason: "generation", requestID: request.diagnosticID)
            }
        }
    }

    /// Bewertet höchstens drei Kandidaten, sortiert nach Distanzfehler.
    private func scoreLoops(
        _ loops: [[GeoPoint]],
        for request: RouteRequest,
        with scorer: RouteScorer,
        diagnostics: RouteDiagnostics? = nil
    ) async -> [RouteCandidate] {
        let selected = Array(loops.sorted {
            abs(polylineLengthMeters($0) - request.targetDistanceMeters)
                < abs(polylineLengthMeters($1) - request.targetDistanceMeters)
        }.prefix(3))
        diagnostics?.record(.scoring, "score_batch_selected", fields: [
            "generated": String(loops.count),
            "selected": String(selected.count)
        ])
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
    private func validCandidates(
        _ candidates: [RouteCandidate],
        for request: RouteRequest,
        diagnostics: RouteDiagnostics? = nil
    ) -> [RouteCandidate] {
        let valid = strictAndRelaxedCandidates(candidates, for: request, diagnostics: diagnostics)
        return valid
    }

    /// Trennt Kandidaten innerhalb des gewünschten Endabstands von denen mit
    /// längerem Rückweg. Erstere behalten ihre Reihenfolge, letztere werden
    /// nach Endabstand sortiert — sie sind die Reserve, damit „keine Route"
    /// nicht mehr vorkommt.
    private func strictAndRelaxedCandidates(
        _ candidates: [RouteCandidate],
        for request: RouteRequest,
        diagnostics: RouteDiagnostics? = nil
    ) -> [RouteCandidate] {
        let filtered = candidates.filter { candidate in
            let distanceValid = candidate.hasTargetDistance(for: request)
            if !distanceValid {
                diagnostics?.record(.distance, "final_distance_outside_tolerance", fields: [
                    "length_m": String(format: "%.2f", candidate.distanceMeters),
                    "target_m": String(format: "%.2f", request.targetDistanceMeters),
                    "error_m": String(format: "%.2f", abs(candidate.distanceMeters - request.targetDistanceMeters)),
                    "tolerance_m": String(format: "%.2f", request.toleranceMeters)
                ])
                return false
            }
            guard request.routeKind == .loopNoTurnaround else { return true }
            let valid = candidate.isValidLoop(for: request)
            if !valid {
                var fields: [String: String] = [
                    "turnaround": candidate.hasTurnaround ? "true" : "false",
                    "simple_loop": candidate.loopAnalysis.isSimpleLoop ? "true" : "false",
                    "repeated_edges": String(candidate.loopAnalysis.repeatedEdgeCount),
                    "revisited_cells": String(candidate.loopAnalysis.revisitedCellCount),
                    "self_intersections": String(candidate.loopAnalysis.selfIntersectionCount)
                ]
                if let first = candidate.polyline.first, let last = candidate.polyline.last {
                    fields["end_gap_m"] = String(format: "%.2f", haversineMeters(first, last))
                    fields["end_gap_limit_m"] = String(format: "%.2f", request.effectiveLoopEndToleranceMeters)
                }
                diagnostics?.record(.geometry, "final_geometry_rejected", fields: fields)
            }
            return valid
        }
        guard request.routeKind == .loopNoTurnaround else { return filtered }
        let limit = request.effectiveLoopEndToleranceMeters
        func gap(_ candidate: RouteCandidate) -> Double {
            guard let first = candidate.polyline.first, let last = candidate.polyline.last else { return 0 }
            return haversineMeters(first, last)
        }
        let strict = filtered.filter { gap($0) <= limit }
        let relaxed = filtered.filter { gap($0) > limit }.sorted { gap($0) < gap($1) }
        if !relaxed.isEmpty {
            diagnostics?.record(.geometry, "final_relaxed_gap_candidates", fields: [
                "count": String(relaxed.count),
                "best_gap_m": String(format: "%.2f", gap(relaxed[0])),
                "limit_m": String(format: "%.2f", limit)
            ])
        }
        return strict + relaxed
    }

    private func makeDiagnosticSummary(_ diagnostics: RouteDiagnostics, resultCount: Int) -> String {
        let routingAttempts = diagnostics.value("routing_attempt")
        let routingFailures = diagnostics.value("routing_failed")
        let geometryCount = diagnostics.value("geometry_rejected")
            + diagnostics.value("final_geometry_rejected")
        let distanceCount = diagnostics.value("distance_rejected")
            + diagnostics.value("final_distance_outside_tolerance")
        let missingElevation = diagnostics.value("elevation_missing")
            + diagnostics.value("final_elevation_missing")
        let excessElevation = diagnostics.value("elevation_budget_rejected")
            + diagnostics.value("final_elevation_over_budget")
        return String(
            format: "Routing %d Calls / %d Fehler · Geometrie %d · Distanz %d · Höhe fehlend %d / über Budget %d · %d Ergebnisse",
            routingAttempts, routingFailures, geometryCount, distanceCount,
            missingElevation, excessElevation, resultCount
        )
    }

    // MARK: - Diagnose-Upload

    private func scheduleAutomaticUpload() {
        automaticUploadTimer?.invalidate()
        automaticUploadTimer = nil
        guard diagnosticSettings.automaticUpload, diagnosticSettings.isConfigured else { return }
        let interval = TimeInterval(diagnosticSettings.intervalMinutes * 60)
        automaticUploadTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            Task { @MainActor in
                await uploadLogs(reason: "automatic")
            }
        }
    }

    @MainActor
    private func uploadLogs(reason: String, requestID: String? = nil) async {
        guard !isUploadingLogs else { return }
        guard reason == "manual" || diagnosticSettings.automaticUpload else { return }
        let snapshot = diagnosticSettings.snapshot()
        guard diagnosticSettings.isConfigured else {
            if reason == "manual" {
                uploadStatus = "Bitte zuerst Host, Benutzername und Passwort in den FTP-Einstellungen eintragen."
            }
            return
        }

        isUploadingLogs = true
        uploadStatus = "Logs werden hochgeladen …"
        defer { isUploadingLogs = false }
        do {
            let remotePath = try await FTPLogUploader().upload(
                settings: snapshot,
                requestID: requestID ?? lastRequest?.diagnosticID
            )
            diagnosticSettings.markUploadSucceeded()
            uploadStatus = "Upload erfolgreich: \(remotePath)"
        } catch let error as FTPLogUploadError {
            uploadStatus = error.localizedDescription
        } catch {
            let message = DiagnosticErrorCode.uploadMessage(
                error,
                redacting: [snapshot.password, snapshot.username]
            )
            uploadStatus = "Upload fehlgeschlagen: \(message)"
        }
    }
}
