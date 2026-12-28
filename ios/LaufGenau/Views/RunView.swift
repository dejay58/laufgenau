import Combine
import SwiftUI

/// Lauf-Modus (M5): Standort-Fixes → RunEngine → Stimme + Anzeige.
/// Ansagen (Nutzer-Vorgabe): genau 10 m vor jeder Abbiegung „In 10
/// Metern … abbiegen“, alle 500 m die Restdistanz, Off-Route-Warnung,
/// Zielankunft. Garmin-Übertragung folgt in M4 (Payload unten wird
/// schon im echten Format erzeugt und angezeigt).
final class RunSessionViewModel: ObservableObject {
    @Published private(set) var statusLine = "Bereit"
    @Published private(set) var remainingText = "–"
    @Published private(set) var nextInstruction = "–"
    @Published private(set) var isRunning = false
    @Published private(set) var currentPoint: GeoPoint?

    private let candidate: RouteCandidate
    private let locationManager: LocationManager
    private let voice = VoiceNavigator()
    private var engine: RunEngine?
    private var cancellable: AnyCancellable?
    private var announcedTurn10: Set<Int> = []
    private var announcedNow: Set<Int> = []
    private var nextRemainingMilestone: Double = .infinity
    private var finishedSpoken = false

    init(candidate: RouteCandidate, locationManager: LocationManager) {
        self.candidate = candidate
        self.locationManager = locationManager
    }

    func start() {
        engine = RunEngine(route: candidate.polyline, maneuvers: candidate.maneuvers)
        announcedTurn10 = []; announcedNow = []; finishedSpoken = false
        var milestone = (candidate.distanceMeters / 500).rounded(.down) * 500
        if milestone >= candidate.distanceMeters { milestone -= 500 }
        nextRemainingMilestone = milestone
        isRunning = true
        statusLine = "Lauf läuft …"
        voice.speak("Lauf gestartet. Noch \(Int(candidate.distanceMeters)) Meter.")
        cancellable = locationManager.$lastFix
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] fix in self?.handle(fix) }
        locationManager.startUpdating()
    }

    func stop() {
        isRunning = false
        cancellable?.cancel()
        locationManager.stopUpdating()
        statusLine = "Lauf beendet"
    }

    private func handle(_ fix: LocationFix) {
        guard let engine, isRunning else { return }
        let progress = engine.update(with: fix)
        currentPoint = fix.point
        remainingText = String(format: "%.0f m", progress.remainingMeters)

        if progress.offRouteAlert {
            statusLine = "⚠️ Route verlassen — bitte zur Strecke zurück"
            voice.speak("Achtung, Route verlassen. Bitte zur Strecke zurücklaufen.")
        }

        if let maneuver = progress.nextManeuver, let dist = progress.distanceToNextManeuver {
            nextInstruction = "\(maneuver.instructionDE) in \(Int(dist)) m"
            if dist <= 10, dist > 2, !announcedTurn10.contains(maneuver.pointIndex) {
                // Genau der gewünschte Satz: „In 10 Metern rechts/links abbiegen“
                announcedTurn10.insert(maneuver.pointIndex)
                voice.announceTurn(kind: maneuver.kind, inMeters: 10)
            } else if dist <= 2, !announcedNow.contains(maneuver.pointIndex) {
                announcedNow.insert(maneuver.pointIndex)
                voice.announceTurn(kind: maneuver.kind, inMeters: 0)
            }
        } else {
            nextInstruction = "Geradeaus weiter"
        }

        // Alle 500 m Restdistanz ansagen (nächster Meilenstein unterschritten)
        if nextRemainingMilestone > 0, progress.remainingMeters <= nextRemainingMilestone {
            voice.announceRemaining(remainingMeters: nextRemainingMilestone)
            nextRemainingMilestone -= 500
        }

        if progress.remainingMeters <= 10, !finishedSpoken {
            finishedSpoken = true
            statusLine = "🎉 Ziel erreicht!"
            voice.speak("Ziel erreicht. Gut gelaufen!")
        }
    }

    /// Zeigt das echte Garmin-Payload (COURSE_FORMAT.md) zur Kontrolle.
    var garminPayloadInfo: String {
        let payload = GarminCourseEncoder().encode(candidate)
        return "Garmin-Kurs bereit: \(payload.totalMeters) m, \(payload.points.count / 3) Punkte, \(payload.turns.count / 2) Abbiegungen (Übertragung in M4)"
    }
}

struct RunView: View {
    let candidate: RouteCandidate
    @StateObject private var session: RunSessionViewModel
    @Environment(\.dismiss) private var dismiss

    init(candidate: RouteCandidate) {
        self.candidate = candidate
        _session = StateObject(wrappedValue: RunSessionViewModel(candidate: candidate, locationManager: LocationManager()))
    }

    var body: some View {
        VStack(spacing: 24) {
            Text(session.statusLine).font(.title3)
            Text(session.remainingText).font(.system(size: 64, weight: .bold))
            Text("noch übrig").foregroundStyle(.secondary)
            Text(session.nextInstruction).font(.title2)
            LaufMapView(polyline: candidate.polyline, userLocation: session.currentPoint)
                .frame(height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            Spacer()
            if session.isRunning {
                Button("Stoppen", role: .destructive) { session.stop() }
                    .font(.title2)
            } else {
                Button("Lauf starten") { session.start() }
                    .font(.title2)
            }
            Text(session.garminPayloadInfo)
                .font(.footnote).foregroundStyle(.secondary)
            Spacer()
        }
        .padding()
        .navigationTitle("Lauf")
        .onDisappear { session.stop() }
    }
}
