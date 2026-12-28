import CoreLocation
import Foundation
import MapLibre
import SwiftUI
import UIKit

/// Native MapLibre-Karte (OpenFreeMap-Liberty-Style = OSM-Vektorkacheln,
/// keine API-Key-Kosten). Zeigt die Routenlinie (weißer Casing + blau),
/// Start-/Wegpunkt-Pins und optional die Live-Position beim Laufen.
///
/// Editor-Gesten: Tippen und Long-Press werden über den Coordinator an
/// SwiftUI gemeldet; welcher Modus zählt, steuert `gestureMode`.
/// - `.tap`:           Tippen setzt einen Wegpunkt (Detailansicht, Modus "Setzen")
/// - `.longPress`:     Long-Press zieht den nächsten Wegpunkt (Modus "Ziehen")
/// - `.none`:          nur Ansehen (Karten-Vorschau / Laufbildschirm)
struct LaufMapView: UIViewRepresentable {
    var polyline: [GeoPoint]
    var waypoints: [GeoPoint] = []
    var userLocation: GeoPoint?
    /// Reiner Standort-Modus (Hauptbildschirm/Start-Picker): ohne Route
    /// auf diesen Punkt zentrieren. Bei leerer Polyline wird stattdessen
    /// userLocation verwendet.
    var centerPoint: GeoPoint?
    var gestureMode: GestureMode = .none
    var onTap: ((GeoPoint) -> Void)?
    var onLongPress: ((GeoPoint, UIGestureRecognizer.State) -> Void)?

    enum GestureMode {
        case none, tap, longPress
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> MLNMapView {
        let styleURL = URL(string: "https://tiles.openfreemap.org/styles/liberty")!
        let mapView = MLNMapView(frame: .zero, styleURL: styleURL)
        mapView.delegate = context.coordinator
        mapView.logoView.isHidden = true

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        mapView.addGestureRecognizer(tap)

        let press = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        press.minimumPressDuration = 0.45
        mapView.addGestureRecognizer(press)

        return mapView
    }

    func updateUIView(_ mapView: MLNMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(mapView)
    }

    final class Coordinator: NSObject, MLNMapViewDelegate {
        var parent: LaufMapView
        private var startAnnotation: MLNPointAnnotation?
        private var userAnnotation: MLNPointAnnotation?
        private var waypointAnnotations: [MLNPointAnnotation] = []
        private var fittedKey = ""

        private let routeSourceID = "laufgenau-route"
        private let casingLayerID = "laufgenau-route-casing"
        private let lineLayerID = "laufgenau-route-line"

        init(parent: LaufMapView) {
            self.parent = parent
        }

        // MARK: - Gesten (Editor)

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard parent.gestureMode == .tap,
                  let mapView = gesture.view as? MLNMapView else { return }
            let coordinate = mapView.convert(gesture.location(in: mapView), toCoordinateFrom: mapView)
            parent.onTap?(GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude))
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard parent.gestureMode == .longPress,
                  let mapView = gesture.view as? MLNMapView else { return }
            let coordinate = mapView.convert(gesture.location(in: mapView), toCoordinateFrom: mapView)
            if gesture.state == .began || gesture.state == .changed {
                mapView.isScrollEnabled = false
            } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                mapView.isScrollEnabled = true
            }
            parent.onLongPress?(
                GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude),
                gesture.state
            )
        }

        // MARK: - MLNMapViewDelegate (beide Varianten; je nach SDK-Version greift eine)

        func mapViewDidFinishLoadingMap(_ mapView: MLNMapView) {
            sync(mapView)
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            sync(mapView)
        }

        // MARK: - Sync (Linie, Pins, Kamera)

        func sync(_ mapView: MLNMapView) {
            syncRouteLine(mapView)
            syncAnnotations(mapView)
            fitIfNeeded(mapView)
        }

        private func syncRouteLine(_ mapView: MLNMapView) {
            guard let style = mapView.style, parent.polyline.count > 1 else { return }
            let coordinates = parent.polyline.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            }
            let feature = MLNPolylineFeature(coordinates: coordinates, count: UInt(coordinates.count))

            if let source = style.source(withIdentifier: routeSourceID) as? MLNShapeSource {
                source.shape = feature
                return
            }

            let source = MLNShapeSource(identifier: routeSourceID, shape: feature, options: nil)
            style.addSource(source)

            let casing = MLNLineStyleLayer(identifier: casingLayerID, source: source)
            casing.lineJoin = NSExpression(forConstantValue: "round")
            casing.lineCap = NSExpression(forConstantValue: "round")
            casing.lineColor = NSExpression(forConstantValue: UIColor.white)
            casing.lineWidth = NSExpression(forConstantValue: 8.0)
            casing.lineOpacity = NSExpression(forConstantValue: 0.9)
            style.addLayer(casing)

            let layer = MLNLineStyleLayer(identifier: lineLayerID, source: source)
            layer.lineJoin = NSExpression(forConstantValue: "round")
            layer.lineCap = NSExpression(forConstantValue: "round")
            layer.lineColor = NSExpression(forConstantValue: UIColor.systemBlue)
            layer.lineWidth = NSExpression(forConstantValue: 4.5)
            style.addLayer(layer)
        }

        private func syncAnnotations(_ mapView: MLNMapView) {
            // Start (= Ziel, Rundkurs)
            if let start = parent.polyline.first {
                if let existing = startAnnotation {
                    existing.coordinate = CLLocationCoordinate2D(
                        latitude: start.latitude, longitude: start.longitude
                    )
                } else {
                    let annotation = MLNPointAnnotation()
                    annotation.coordinate = CLLocationCoordinate2D(
                        latitude: start.latitude, longitude: start.longitude
                    )
                    annotation.title = "Start / Ziel"
                    mapView.addAnnotation(annotation)
                    startAnnotation = annotation
                }
            }

            // Wegpunkte (Editor): wenige Pins — einfach neu setzen
            for annotation in waypointAnnotations {
                mapView.removeAnnotation(annotation)
            }
            waypointAnnotations = parent.waypoints.enumerated().map { index, waypoint in
                let annotation = MLNPointAnnotation()
                annotation.coordinate = CLLocationCoordinate2D(
                    latitude: waypoint.latitude, longitude: waypoint.longitude
                )
                annotation.title = "Wegpunkt \(index + 1)"
                mapView.addAnnotation(annotation)
                return annotation
            }

            // Live-Position (Laufbildschirm)
            if let user = parent.userLocation {
                if let existing = userAnnotation {
                    existing.coordinate = CLLocationCoordinate2D(
                        latitude: user.latitude, longitude: user.longitude
                    )
                } else {
                    let annotation = MLNPointAnnotation()
                    annotation.coordinate = CLLocationCoordinate2D(
                        latitude: user.latitude, longitude: user.longitude
                    )
                    annotation.title = "Du"
                    mapView.addAnnotation(annotation)
                    userAnnotation = annotation
                }
            } else if let existing = userAnnotation {
                mapView.removeAnnotation(existing)
                userAnnotation = nil
            }
        }

        /// Kamera nur neu ausrichten, wenn sich die Route selbst ändert
        /// (nicht beim Ziehen von Wegpunkten oder bei jedem GPS-Fix).
        private func fitIfNeeded(_ mapView: MLNMapView) {
            // Standort-Modus ohne Route: auf den Punkt zentrieren
            // (Schlüssel grob gerundet, damit GPS-Jitter nicht ständig fittet).
            if parent.polyline.count < 2 {
                guard let center = parent.centerPoint ?? parent.userLocation else { return }
                let key = "center-\(Int((center.latitude * 1000).rounded()))"
                    + "-\(Int((center.longitude * 1000).rounded()))"
                guard key != fittedKey else { return }
                fittedKey = key
                mapView.setCenter(
                    CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
                    zoomLevel: 15,
                    animated: true
                )
                return
            }
            guard parent.polyline.count > 1,
                  let first = parent.polyline.first,
                  let last = parent.polyline.last else { return }
            let key = "\(parent.polyline.count)-\(first.latitude)-\(first.longitude)"
                + "-\(last.latitude)-\(last.longitude)"
                + "-\(Int(polylineLengthMeters(parent.polyline)))"
            guard key != fittedKey else { return }
            fittedKey = key

            let latitudes = parent.polyline.map(\.latitude)
            let longitudes = parent.polyline.map(\.longitude)
            guard let minLatitude = latitudes.min(), let maxLatitude = latitudes.max(),
                  let minLongitude = longitudes.min(), let maxLongitude = longitudes.max()
            else { return }

            let center = CLLocationCoordinate2D(
                latitude: (minLatitude + maxLatitude) / 2,
                longitude: (minLongitude + maxLongitude) / 2
            )
            let span = max(maxLatitude - minLatitude, maxLongitude - minLongitude)
            let zoom: Double = span > 0
                ? min(16.0, max(11.0, log2(360.0 / span) - 0.6))
                : 14.0
            mapView.setCenter(center, zoomLevel: zoom, animated: true)
        }
    }
}
