import SwiftUI

/// Fallback, wenn kein (brauchbarer) GPS-Standort ermittelt werden kann:
/// Der Nutzer setzt seinen Startpunkt selbst per Tipp auf die Karte.
/// Wird als Sheet aus der Hauptansicht präsentiert.
struct StartPickerView: View {
    var initialCenter: GeoPoint
    var onConfirm: (GeoPoint) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var picked: GeoPoint?

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Text("Kein GPS-Standort möglich (z. B. im Gebäude oder "
                     + "ohne Empfang). Tippe auf die Karte, um deinen "
                     + "Startpunkt selbst festzulegen.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                LaufMapView(
                    polyline: [],
                    waypoints: picked.map { [$0] } ?? [],
                    centerPoint: picked ?? initialCenter,
                    gestureMode: .tap,
                    onTap: { picked = $0 }
                )
                .frame(maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 16))

                if let picked {
                    Text(String(format: "Startpunkt: %.5f, %.5f",
                                picked.latitude, picked.longitude))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Noch kein Punkt gewählt — einfach auf die Karte tippen.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Button("Diesen Punkt als Start verwenden") {
                    guard let picked else { return }
                    onConfirm(picked)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(picked == nil)
                .frame(maxWidth: .infinity)
            }
            .padding()
            .navigationTitle("Startpunkt wählen")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                }
            }
        }
    }
}
