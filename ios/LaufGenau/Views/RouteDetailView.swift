import SwiftUI
import UIKit

/// Karten-Detail + Editor (M1-Karte, M3-Editor): Route auf der
/// MapLibre-Karte, Höhenprofil, Live-Kennzahlen und Abbiegehinweise.
/// Wegpunkte lassen sich per Long-Press ziehen oder per Tipp setzen —
/// danach wird die Strecke per OSRM neu geroutet und frisch bewertet
/// (Distanz/Höhe/Surface/Verkehr/Manöver). "Auf Ziel-Distanz trimmen"
/// skaliert die Wegpunkte iterativ, bis die Länge im Zielkorridor liegt.
struct RouteDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: RouteDetailModel
    @StateObject private var savedStore = SavedRoutesStore.shared
    @State private var editMode: EditMode = .move
    @State private var showingSaveAlert = false
    @State private var showingDeleteAlert = false
    @State private var saveName = ""

    enum EditMode {
        case move, add
    }

    init(candidate: RouteCandidate, request: RouteRequest) {
        _model = StateObject(wrappedValue: RouteDetailModel(candidate: candidate, request: request))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                LaufMapView(
                    polyline: model.candidate.polyline,
                    waypoints: model.waypoints,
                    gestureMode: editMode == .move ? .longPress : .tap,
                    onTap: { point in model.handleTap(point) },
                    onLongPress: { point, state in model.handleLongPress(point, state: state) }
                )
                .frame(height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 16))

                statsGrid
                elevationProfile
                crossingList
                editorControls

                if let error = model.errorText {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                NavigationLink {
                    RunView(candidate: model.candidate)
                } label: {
                    Text("▶  Lauf starten")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Text("Bearbeiten: Modus wählen, dann auf der Karte ziehen "
                     + "bzw. tippen. Distanz, Höhe und Hinweise aktualisieren live.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                maneuverList
            }
            .padding()
        }
        .navigationTitle("Route")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                let matchingSaved = savedStore.savedRoute(matching: model.candidate)
                if matchingSaved != nil {
                    Button(role: .destructive) {
                        showingDeleteAlert = true
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                    }
                    .accessibilityLabel("Gespeicherte Route löschen")
                }
                Button {
                    saveName = String(format: "%.1f km · %@",
                                      model.candidate.distanceMeters / 1000,
                                      model.candidate.routeKind == .loopNoTurnaround ? "Runde" : "Strecke")
                    showingSaveAlert = true
                } label: {
                    Image(systemName: matchingSaved != nil ? "star.fill" : "star")
                        .foregroundStyle(matchingSaved != nil ? .yellow : .primary)
                }
                .accessibilityLabel(matchingSaved != nil ? "Als Favorit gespeichert" : "Als Favorit speichern")
            }
        }
        .alert("Route löschen?", isPresented: $showingDeleteAlert) {
            Button("Löschen", role: .destructive) {
                if let saved = savedStore.savedRoute(matching: model.candidate) {
                    savedStore.delete(id: saved.id)
                    dismiss()
                }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Diese gespeicherte Route wird dauerhaft vom Gerät entfernt.")
        }
        .alert("Route speichern", isPresented: $showingSaveAlert) {
            TextField("Name (z. B. Abendrunde Prater)", text: $saveName)
            Button("Speichern") {
                savedStore.save(candidate: model.candidate, name: saveName)
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Die Route wird lokal gespeichert und ist auch offline verfügbar.")
        }
        .task { await model.loadElevationProfile() }
    }

    // MARK: - Kennzahlen

    private var statsGrid: some View {
        let candidate = model.candidate
        let distanceOK = abs(candidate.distanceMeters - model.request.targetDistanceMeters)
            <= model.request.toleranceMeters
        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            statBadge(
                title: "Distanz",
                value: String(format: "%.2f km", candidate.distanceMeters / 1000),
                detail: String(format: "Ziel %.2f km ±%.0f m", model.request.targetDistanceMeters / 1000, model.request.toleranceMeters),
                ok: distanceOK
            )
            statBadge(
                title: "Anstieg / Höhenunterschied",
                value: candidate.hasElevationData
                    ? String(format: "~%.0f m / ~%.0f m", candidate.elevationGainMeters, candidate.elevationRangeMeters)
                    : "unbekannt",
                detail: candidate.hasElevationData
                    ? "Budget je ≤ \(Int(model.request.maxElevationGainMeters)) m"
                    : "DEM-Daten nicht verfügbar",
                ok: candidate.hasElevationData
                    && candidate.elevationGainMeters <= model.request.maxElevationGainMeters
                    && candidate.elevationRangeMeters <= model.request.maxElevationRangeMeters
            )
            statBadge(
                title: "Abbiegestellen",
                value: "\(candidate.maneuvers.count)",
                detail: model.request.routeKind == .loopNoTurnaround
                    ? (candidate.isValidLoop(for: model.request)
                        ? "Echte Runde: keine Straße doppelt"
                        : "Runde ungültig: Wiederholung, Wende oder Endabstand")
                    : "Wende erlaubt",
                ok: candidate.isValidLoop(for: model.request)
            )
            if let shares = candidate.surfaceShares,
               let top = shares.sorted(by: { $0.value > $1.value }).first {
                statBadge(
                    title: "Untergrund",
                    value: "\(surfaceLabel(for: top.key)) \(Int(top.value * 100)) %",
                    detail: String(format: "Anteil der Strecke · Autostraßen %.0f %%", (candidate.busyRoadShare ?? 0) * 100),
                    ok: (candidate.busyRoadShare ?? 0) <= 0.15
                )
            } else {
                statBadge(
                    title: "Untergrund",
                    value: "unbekannt",
                    detail: "keine OSM-Daten für diese Route",
                    ok: true
                )
            }
        }
    }

    private func statBadge(title: String, value: String, detail: String, ok: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(ok ? Color.green.opacity(0.55) : Color.orange.opacity(0.8), lineWidth: 1.5)
        )
    }

    // MARK: - Höhenprofil

    private var elevationProfile: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Höhenprofil")
                .font(.headline)
            if let heights = model.elevations, heights.count > 1 {
                ElevationProfileChart(heights: heights)
                    .frame(height: 90)
                let low = heights.min() ?? 0
                let high = heights.max() ?? 0
                Text(String(format: "tiefster Punkt ~%.0f m · höchster ~%.0f m · Unterschied ~%.0f m",
                            low, high, high - low))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Höhenunterschied = höchster minus tiefster Punkt dieser Route. Der Anstieg zählt dagegen alle Bergauf-Meter zusammen und ist deshalb größer.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if model.isLoadingElevation {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Höhenprofil wird geladen …")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Höhenprofil nicht verfügbar (DEM-Abruf fehlgeschlagen).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Fahrbahnüberquerungen

    private var crossingList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Fahrbahnüberquerungen")
                .font(.headline)
            if let crossings = model.candidate.crossings {
                Text("\(crossings.count) erkannt · in Reihenfolge ab Start")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if crossings.isEmpty {
                    Text("Keine Überquerung von den verfügbaren OSM/Valhalla-Daten erkannt. Nicht erfasste Markierungen können fehlen.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(crossings.enumerated()), id: \.offset) { index, crossing in
                        let nameSuffix = crossing.name.map { " · \($0)" } ?? ""
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(index + 1). \(crossing.kindDE)\(nameSuffix)")
                                .font(.subheadline)
                            Text(String(format: "ab Start ~%.0f m", crossing.distanceAlongMeters))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(crossing.detailDE)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Text("Überquerungen sind derzeit unbekannt, weil die OSM/Valhalla-Attribute nicht verfügbar sind.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Editor

    private var editorControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Route anpassen")
                .font(.headline)
            Picker("Wegpunkt-Modus", selection: $editMode) {
                Text("Ziehen").tag(EditMode.move)
                Text("Setzen").tag(EditMode.add)
            }
            .pickerStyle(.segmented)

            Text(editMode == .move
                 ? "Long-Press auf einen Wegpunkt und ziehen — die Strecke wird beim Loslassen neu geroutet."
                 : "Auf die Karte tippen, um einen Wegpunkt zu setzen. Tipp auf einen vorhandenen Wegpunkt wählt ihn aus.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let selected = model.selectedWaypoint {
                Text("Wegpunkt \(selected + 1) ausgewählt")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button("Ausgewählten löschen") { model.deleteSelected() }
                    .disabled(model.selectedWaypoint == nil || model.isWorking)
                Button("Letzten löschen") { model.deleteLast() }
                    .disabled(model.waypoints.isEmpty || model.isWorking)
            }
            .buttonStyle(.bordered)

            HStack(spacing: 10) {
                Button("Auf Ziel-Distanz trimmen") {
                    Task { await model.trimToTarget() }
                }
                .disabled(model.isWorking || model.waypoints.isEmpty)
                Button("Zurücksetzen") { model.reset() }
                    .disabled(model.isWorking)
            }
            .buttonStyle(.bordered)

            if model.isWorking {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Strecke wird neu berechnet …")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Abbiegehinweise

    private var maneuverList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Abbiegehinweise")
                .font(.headline)
            if model.candidate.maneuvers.isEmpty {
                Text("Keine scharfen Abbiegungen erkannt.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(model.candidate.maneuvers.enumerated()), id: \.offset) { _, maneuver in
                    HStack {
                        Text(String(format: "%.0f m", maneuver.distanceAlongMeters))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .leading)
                        Text(maneuver.instructionDE)
                            .font(.subheadline)
                    }
                }
            }
        }
    }
}

/// Einfaches Höhenprofil als gefüllte Linie (reines SwiftUI).
private struct ElevationProfileChart: View {
    let heights: [Double]

    var body: some View {
        GeometryReader { geometry in
            let minimum = heights.min() ?? 0
            let maximum = heights.max() ?? 1
            let span = max(maximum - minimum, 1.0)
            let points: [CGPoint] = heights.enumerated().map { index, height in
                CGPoint(
                    x: geometry.size.width * CGFloat(index) / CGFloat(max(heights.count - 1, 1)),
                    y: geometry.size.height
                        - CGFloat((height - minimum) / span) * (geometry.size.height - 10)
                        - 5
                )
            }

            ZStack {
                Path { path in
                    guard let first = points.first else { return }
                    path.move(to: CGPoint(x: first.x, y: geometry.size.height))
                    path.addLine(to: first)
                    for point in points.dropFirst() {
                        path.addLine(to: point)
                    }
                    path.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height))
                    path.closeSubpath()
                }
                .fill(Color.blue.opacity(0.20))

                Path { path in
                    guard let first = points.first else { return }
                    path.move(to: first)
                    for point in points.dropFirst() {
                        path.addLine(to: point)
                    }
                }
                .stroke(Color.blue, lineWidth: 2)
            }
        }
    }
}

// MARK: - Model

@MainActor
final class RouteDetailModel: ObservableObject {
    @Published private(set) var candidate: RouteCandidate
    @Published var waypoints: [GeoPoint]
    @Published private(set) var elevations: [Double]?
    @Published private(set) var isWorking: Bool = false
    @Published private(set) var isLoadingElevation: Bool = false
    @Published var selectedWaypoint: Int? = nil
    @Published var errorText: String? = nil

    let request: RouteRequest
    private let original: RouteCandidate
    private let provider: OSRMRoutingProvider
    private var dragIndex: Int?

    init(candidate: RouteCandidate, request: RouteRequest) {
        self.candidate = candidate
        self.original = candidate
        self.request = request
        self.provider = OSRMRoutingProvider(
            preferSideRoads: true,
            avoidBusyRoads: request.avoidBusyRoads
        )
        self.waypoints = Self.deriveWaypoints(from: candidate.polyline)
    }

    /// Fünf gleichmäßig über die Runde verteilte Steuer-Wegpunkte.
    static func deriveWaypoints(from polyline: [GeoPoint], count: Int = 5) -> [GeoPoint] {
        guard polyline.count > 2 else { return [] }
        var cumulative: [Double] = [0]
        for index in 1..<polyline.count {
            cumulative.append(cumulative[index - 1]
                + haversineMeters(polyline[index - 1], polyline[index]))
        }
        let total = cumulative.last ?? 0
        guard total > 0 else { return [] }

        var result: [GeoPoint] = []
        for step in 1...count {
            let target = total * Double(step) / Double(count + 1)
            var nearestIndex = 0
            for index in 1..<cumulative.count where cumulative[index] <= target {
                nearestIndex = index
            }
            result.append(polyline[nearestIndex])
        }
        return result
    }

    // MARK: Karten-Gesten

    func handleTap(_ point: GeoPoint) {
        if let nearest = nearestWaypointIndex(to: point, withinMeters: 80) {
            selectedWaypoint = nearest
            errorText = nil
            return
        }
        insertWaypoint(point)
        Task { await reroute() }
    }

    func handleLongPress(_ point: GeoPoint, state: UIGestureRecognizer.State) {
        switch state {
        case .began:
            guard let nearest = nearestWaypointIndex(to: point, withinMeters: 150) else { return }
            dragIndex = nearest
            selectedWaypoint = nearest
            waypoints[nearest] = point
        case .changed:
            if let index = dragIndex {
                waypoints[index] = point
            }
        case .ended:
            if dragIndex != nil {
                Task { await reroute() }
            }
            dragIndex = nil
        default:
            break
        }
    }

    // MARK: Aktionen

    func deleteSelected() {
        guard let index = selectedWaypoint, waypoints.indices.contains(index) else { return }
        waypoints.remove(at: index)
        selectedWaypoint = nil
        Task { await reroute() }
    }

    func deleteLast() {
        guard !waypoints.isEmpty else { return }
        waypoints.removeLast()
        if let selected = selectedWaypoint, selected >= waypoints.count {
            selectedWaypoint = nil
        }
        Task { await reroute() }
    }

    func reset() {
        candidate = original
        waypoints = Self.deriveWaypoints(from: original.polyline)
        selectedWaypoint = nil
        errorText = nil
        Task { await loadElevationProfile() }
    }

    /// Wegpunkte radial um den Start skalieren, bis die geroutete
    /// Länge im Zielkorridor liegt (max. 3 Runden, beste bleibt).
    func trimToTarget() async {
        guard let start = candidate.polyline.first, !waypoints.isEmpty else { return }
        var bestCandidate = candidate
        var bestWaypoints = waypoints
        var bestError = abs(candidate.distanceMeters - request.targetDistanceMeters)

        for _ in 0..<3 {
            let current = candidate.distanceMeters
            if abs(current - request.targetDistanceMeters) <= request.toleranceMeters { break }
            let factor = request.targetDistanceMeters / current
            waypoints = waypoints.map { waypoint in
                GeoPoint(
                    latitude: start.latitude + (waypoint.latitude - start.latitude) * factor,
                    longitude: start.longitude + (waypoint.longitude - start.longitude) * factor
                )
            }
            await reroute()
            let error = abs(candidate.distanceMeters - request.targetDistanceMeters)
            if error < bestError {
                bestError = error
                bestCandidate = candidate
                bestWaypoints = waypoints
            }
        }
        if bestError <= request.toleranceMeters {
            candidate = bestCandidate
            waypoints = bestWaypoints
            errorText = nil
        } else {
            candidate = original
            waypoints = Self.deriveWaypoints(from: original.polyline)
            errorText = String(format: "Die Ziel-Distanz konnte nicht innerhalb von ±%.0f m erreicht werden. Die vorherige Route bleibt erhalten.", request.toleranceMeters)
        }
        selectedWaypoint = nil
    }

    func loadElevationProfile() async {
        isLoadingElevation = true
        defer { isLoadingElevation = false }
        elevations = try? await provider.elevations(along: candidate.polyline)
    }

    // MARK: Intern

    private func reroute() async {
        guard let start = candidate.polyline.first else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            // Bei einer Runde mit erlaubtem Endabstand nicht künstlich
            // wieder zum Start routten; der bisherige Endpunkt bleibt erhalten.
            let endpoint = candidate.polyline.last ?? start
            let routed = try await provider.route(through: [start] + waypoints + [endpoint])
            let scorer = RouteScorer(provider: provider)
            let revised = await scorer.score(polyline: routed, for: request)
            if !revised.hasTargetDistance(for: request) {
                waypoints = Self.deriveWaypoints(from: candidate.polyline)
                errorText = "Diese Änderung läge außerhalb des Zielkorridors von höchstens ±100 m. Die vorherige Route bleibt erhalten."
                return
            }
            if request.routeKind == .loopNoTurnaround && !revised.isValidLoop(for: request) {
                waypoints = Self.deriveWaypoints(from: candidate.polyline)
                errorText = "Diese Änderung würde die Runde ungültig machen (wiederholte Straße, Kehrtwendung oder zu großer Endabstand). Die vorherige Route bleibt erhalten."
                return
            }
            candidate = revised
            errorText = nil
            await loadElevationProfile()
        } catch {
            errorText = "Neues Routing fehlgeschlagen — Route unverändert. Bitte erneut versuchen."
        }
    }

    private func insertWaypoint(_ point: GeoPoint) {
        let along = alongDistance(to: point, on: candidate.polyline)
        var index = waypoints.count
        for (position, waypoint) in waypoints.enumerated() {
            if alongDistance(to: waypoint, on: candidate.polyline) > along {
                index = position
                break
            }
        }
        waypoints.insert(point, at: index)
        selectedWaypoint = index
    }

    private func nearestWaypointIndex(to point: GeoPoint, withinMeters: Double) -> Int? {
        var best: (index: Int, distance: Double)?
        for (index, waypoint) in waypoints.enumerated() {
            let distance = haversineMeters(point, waypoint)
            if distance <= withinMeters && (best == nil || distance < best!.distance) {
                best = (index, distance)
            }
        }
        return best?.index
    }

    /// Distanz entlang der Polyline bis zum Punkt auf der Strecke,
    /// der `point` am nächsten liegt.
    private func alongDistance(to point: GeoPoint, on polyline: [GeoPoint]) -> Double {
        var bestDistance = Double.greatestFiniteMagnitude
        var bestAlong = 0.0
        var accumulated = 0.0
        for index in 1..<polyline.count {
            accumulated += haversineMeters(polyline[index - 1], polyline[index])
            let distance = haversineMeters(point, polyline[index])
            if distance < bestDistance {
                bestDistance = distance
                bestAlong = accumulated
            }
        }
        return bestAlong
    }
}
