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
            ScrollView {
                VStack(spacing: 16) {
                    locationCard
                    runCard
                    optionsCard
                    resultsSection
                    favoritesSection
                    diagnosticsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("RunningMaps")
            .navigationBarTitleDisplayMode(.large)
            .safeAreaInset(edge: .bottom, spacing: 0) { generateBar }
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

    // MARK: - Karten des Startbildschirms

    /// Startpunkt: Karte oben, darunter eine Zeile mit Status und zwei Aktionen.
    private var locationCard: some View {
        RMCard("Startpunkt", systemImage: "location.circle.fill") {
            LaufMapView(
                polyline: [],
                userLocation: displayStart,
                centerPoint: displayStart ?? wienFallback
            )
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack(alignment: .top, spacing: 8) {
                if isLocating {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: locationSymbol)
                        .font(.footnote)
                        .foregroundStyle(isStartReady ? Color.accentColor : Color.orange)
                }
                Text(locationText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

            if locationManager.authorization == .denied || locationManager.authorization == .restricted {
                Label("Standort nicht freigegeben — in den iPhone-Einstellungen erlauben oder Startpunkt auf der Karte wählen.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await acquireLocationAtStart() }
                } label: {
                    Label(isLocating ? "Ermittle …" : "Neu ermitteln", systemImage: "location.fill")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isLocating)

                Button {
                    showingStartPicker = true
                } label: {
                    Label("Karte", systemImage: "mappin.and.ellipse")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isGenerating)
            }

            if startPointSource.hasPrefix("Karte") {
                Button {
                    startPoint = nil
                    startPointSource = ""
                } label: {
                    Label("Manuellen Start verwerfen", systemImage: "arrow.uturn.backward")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
            }
        }
    }

    /// Distanz groß, Streckenart als Segmente, Höhen- und Rückweg-Grenze als Chips.
    private var runCard: some View {
        RMCard("Dein Lauf", systemImage: "figure.run") {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(String(format: "%.1f", settingsStore.targetKm))
                    .font(.system(size: 48, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("km")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            Slider(value: $settingsStore.targetKm, in: 1...30, step: 0.5)
                .tint(.accentColor)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([3.0, 5.0, 10.0, 15.0, 21.0], id: \.self) { preset in
                        ChoiceChip(
                            title: String(format: "%.0f km", preset),
                            isSelected: abs(settingsStore.targetKm - preset) < 0.01
                        ) {
                            settingsStore.targetKm = preset
                        }
                    }
                }
                .padding(.vertical, 1)
            }

            Picker("Streckenart", selection: $settingsStore.routeKind) {
                ForEach(RouteKind.allCases, id: \.self) { kind in
                    Text(kind.titleDE).tag(kind)
                }
            }
            .pickerStyle(.segmented)

            Text(settingsStore.routeKind.detailDE)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            RMValueRow(
                label: "Höhenunterschied",
                value: "\(Int(settingsStore.maxElevationMeters)) m",
                detail: "Höchster minus tiefster Punkt der Runde."
            )
            Slider(value: $settingsStore.maxElevationMeters, in: 0...300, step: 10)

            if settingsStore.routeKind == .loopNoTurnaround {
                Divider()
                RMValueRow(
                    label: "Rückweg zum Start",
                    value: settingsStore.loopEndToleranceMeters < 50
                        ? "geschlossen"
                        : "max. \(Int(settingsStore.loopEndToleranceMeters)) m",
                    detail: "0 m heißt: Die Runde endet wieder am Startpunkt."
                )
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach([0.0, 100.0, 300.0, 500.0, 1000.0], id: \.self) { meters in
                            ChoiceChip(
                                title: meters < 50 ? "geschlossen" : "\(Int(meters)) m",
                                isSelected: abs(settingsStore.loopEndToleranceMeters - meters) < 1
                            ) {
                                settingsStore.loopEndToleranceMeters = meters
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }

    /// Feinjustierung: Untergrund und Verkehr, bewusst klein gehalten.
    private var optionsCard: some View {
        RMCard("Untergrund & Verkehr", systemImage: "slider.horizontal.3") {
            HStack {
                Label("Untergrund", systemImage: "road.lanes")
                    .font(.subheadline)
                    .labelStyle(.titleAndIcon)
                Spacer(minLength: 8)
                Picker("Untergrund", selection: $settingsStore.surface) {
                    ForEach(SurfacePreset.allCases, id: \.self) { preset in
                        Text(preset.titleDE).tag(preset)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            Divider()

            Toggle(isOn: $settingsStore.avoidBusyRoads) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hauptstraßen meiden")
                        .font(.subheadline)
                    Text("Bevorzugt Wohn-, Seiten- und Fußwege")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Text("Untergrund und Verkehr beeinflussen nur die Bewertung — Distanz und Höhen bleiben unverändert.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Ergebnisse

    @ViewBuilder
    private var resultsSection: some View {
        if isGenerating {
            RMCard("Suche läuft", systemImage: "point.3.connected.trianglepath.dotted") {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Rundkurse werden gesucht …")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if let notice = elevationNotice, !results.isEmpty {
            noticeCard(
                text: notice,
                systemImage: "mountain.2.fill",
                color: .orange
            )
        }

        if generationFailed && !isGenerating {
            noticeCard(
                text: settingsStore.routeKind == .loopNoTurnaround
                    ? "Keine Runde gefunden. Tipp: Rückweg auf 300 m stellen, Höhenunterschied erhöhen oder einen anderen Startpunkt wählen."
                    : "Keine Strecke im Zielkorridor (±2 %) gefunden. Bitte Distanz oder Höhenunterschied anpassen.",
                systemImage: "exclamationmark.triangle.fill",
                color: .orange
            )
        }

        if let best = results.first {
            RMCard("Karte", systemImage: "map.fill") {
                LaufMapView(polyline: best.polyline)
                    .frame(height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }

        if !results.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Vorschläge")
                        .font(.headline)
                    Spacer()
                    Text("\(results.count)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)

                ForEach(Array(results.enumerated()), id: \.offset) { index, candidate in
                    resultCard(index: index, candidate: candidate)
                }
            }
        } else if !isGenerating && !generationFailed {
            RMCard("Bereit", systemImage: "sparkles") {
                Text("Distanz wählen und unten auf „Rundkurse suchen\u{201C} tippen. Du bekommst bis zu drei Vorschläge mit Karte.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func resultCard(index: Int, candidate: RouteCandidate) -> some View {
        let targetDistance = lastRequest?.targetDistanceMeters ?? settingsStore.targetKm * 1000
        let gap: Double? = {
            guard candidate.routeKind == .loopNoTurnaround, candidate.polyline.count > 1 else { return nil }
            return haversineMeters(candidate.polyline[0], candidate.polyline[candidate.polyline.count - 1])
        }()
        let loopValid = lastRequest.map { candidate.isValidLoop(for: $0) } ?? candidate.loopAnalysis.isSimpleLoop
        let topSurface: (key: String, share: Double)? = candidate.surfaceShares?
            .max(by: { $0.value < $1.value })
            .map { (key: $0.key, share: $0.value) }

        return NavigationLink {
            if let request = lastRequest {
                RouteDetailView(candidate: candidate, request: request)
            } else {
                RunView(candidate: candidate)
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Text("\(index + 1)")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 26, height: 26)
                    .background(Color.accentColor.opacity(0.14), in: Circle())

                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(String(format: "%.2f km", candidate.distanceMeters / 1000))
                            .font(.headline)
                            .monospacedDigit()
                        Text(String(format: "Ziel %.1f km", targetDistance / 1000))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 6) {
                        MetricChip(
                            systemImage: candidate.routeKind == .loopNoTurnaround ? "arrow.triangle.2.circlepath" : "arrow.left.arrow.right",
                            text: candidate.routeKind == .loopNoTurnaround ? (loopValid ? "Runde" : "ungültig") : "Wende",
                            tint: candidate.routeKind == .loopNoTurnaround && loopValid ? .green : .orange
                        )
                        if let gap {
                            MetricChip(
                                systemImage: "flag.checkered",
                                text: gap < 25 ? "am Start" : String(format: "%.0f m zum Start", gap)
                            )
                        }
                        MetricChip(
                            systemImage: "mountain.2",
                            text: candidate.hasElevationData
                                ? String(format: "%.0f m", candidate.elevationRangeMeters)
                                : "Höhe ?",
                            tint: candidate.hasElevationData
                                && candidate.elevationRangeMeters > requestRangeLimit ? .orange : .secondary
                        )
                    }

                    if let topSurface {
                        Text("\(surfaceLabel(for: topSurface.key)) \(Int(topSurface.share * 100)) % · Autostraßen \(Int((candidate.busyRoadShare ?? 0) * 100)) %")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                if index < results.count { results.remove(at: index) }
            } label: {
                Label("Entfernen", systemImage: "trash")
            }
        }
    }

    private var requestRangeLimit: Double {
        lastRequest?.maxElevationRangeMeters ?? settingsStore.maxElevationMeters
    }

    private func noticeCard(text: String, systemImage: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(color.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Favoriten

    @ViewBuilder
    private var favoritesSection: some View {
        if !savedStore.routes.isEmpty {
            RMCard("Favoriten", systemImage: "star.fill", accent: .yellow) {
                VStack(spacing: 10) {
                    ForEach(Array(savedStore.routes.enumerated()), id: \.offset) { index, saved in
                        NavigationLink {
                            RouteDetailView(candidate: saved.toCandidate(), request: savedRequest(for: saved))
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(saved.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(savedSubtitle(saved))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                savedStore.delete(at: IndexSet(integer: index))
                            } label: {
                                Label("Löschen", systemImage: "trash")
                            }
                        }
                        if index < savedStore.routes.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func savedRequest(for saved: SavedRoute) -> RouteRequest {
        RouteRequest(
            start: saved.polyline.first ?? wienFallback,
            targetDistanceMeters: saved.distanceMeters,
            maxElevationGainMeters: settingsStore.maxElevationMeters,
            maxElevationRangeMeters: settingsStore.maxElevationMeters,
            surface: settingsStore.surface,
            trafficAvoidance: settingsStore.trafficAvoidance,
            routeKind: saved.routeKind,
            loopEndToleranceMeters: settingsStore.loopEndToleranceMeters
        )
    }

    private func savedSubtitle(_ saved: SavedRoute) -> String {
        let elevation = saved.elevationGainMeters >= 0
            ? String(format: "Anstieg %.0f m", saved.elevationGainMeters)
            : "Höhen unbekannt"
        let kind = saved.routeKind == .loopNoTurnaround ? "Runde" : "Wende"
        return String(format: "%.2f km · %@ · %@", saved.distanceMeters / 1000, elevation, kind)
    }

    // MARK: - Diagnose

    private var diagnosticsSection: some View {
        RMCard("Diagnose", systemImage: "wrench.and.screwdriver") {
            if !lastDiagnosticSummary.isEmpty {
                Text(lastDiagnosticSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await uploadLogs(reason: "manual") }
                } label: {
                    Label(isUploadingLogs ? "Lädt hoch …" : "Log hochladen", systemImage: "arrow.up.circle")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isUploadingLogs)

                Button {
                    showingDiagnosticSettings = true
                } label: {
                    Label("FTP", systemImage: "gearshape")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            if !uploadStatus.isEmpty {
                Text(uploadStatus)
                    .font(.caption)
                    .foregroundStyle(isUploadingLogs ? Color.secondary : Color.accentColor)
            }

            DisclosureGroup("Details") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Letzter Upload: \(diagnosticSettings.lastSuccessfulUploadText)")
                    Text("Automatischer Upload: \(diagnosticSettings.automaticUpload ? "alle \(diagnosticSettings.intervalMinutes) Min." : "aus")")
                    Text("Lokale JSONL-Logs, ohne Zugangsdaten.")
                    Text("Kurs für die Garmin Vivoactive 5 folgt mit der Connect-IQ-App (M4).")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            }
            .font(.footnote)
        }
    }

    // MARK: - Hauptaktion

    private var generateBar: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                generate()
            } label: {
                HStack(spacing: 8) {
                    if isGenerating {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: settingsStore.routeKind == .loopNoTurnaround ? "arrow.triangle.2.circlepath" : "figure.run")
                    }
                    Text(generateButtonTitle)
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isGenerating || isLocating)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
        }
        .background(.ultraThinMaterial)
    }

    private var generateButtonTitle: String {
        if isGenerating { return "Suche läuft …" }
        return settingsStore.routeKind == .loopNoTurnaround
            ? String(format: "%.1f-km-Runde suchen", settingsStore.targetKm)
            : String(format: "%.1f-km-Strecke suchen", settingsStore.targetKm)
    }

    // MARK: - Standort-Texte

    private var isStartReady: Bool {
        displayStart != nil && !isLocating
    }

    private var locationSymbol: String {
        displayStart == nil ? "location.slash" : "location.fill"
    }

    private var locationText: String {
        if isLocating {
            return "GPS wird ermittelt … im Gebäude kann das etwas dauern."
        }
        if let startPoint, startPointSource.hasPrefix("Karte") {
            return String(format: "Startpunkt auf der Karte gewählt: %.5f, %.5f",
                          startPoint.latitude, startPoint.longitude)
        }
        if let fix = locationManager.lastFix {
            let grob = fix.accuracyMeters > 65 ? " (grobe Ermittlung)" : ""
            return String(format: "Aktueller Standort, ±%.0f m%@", fix.accuracyMeters, grob)
        }
        return "Noch kein Standort — ermitteln lassen oder auf der Karte wählen."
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
