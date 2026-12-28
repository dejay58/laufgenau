import CoreLocation
import Foundation

/// Standort: Berechtigung + laufende Fixes → LocationFix für RunEngine/UI.
/// CoreLocation fusioniert hier von selbst (GPS/WLAN/Funkzelle): draußen
/// kommt der Satelliten-Fix, im Gebäude oft nur ein gröberer Fix —
/// die App wartet auf Genauigkeit gestaffelt (s. ContentView: erst
/// ≤65 m annehmen, sonst nach Wartezeit ≤200 m, sonst Karten-Picker).
final class LocationManager: NSObject, ObservableObject {
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var lastFix: LocationFix?
    @Published private(set) var lastError: String?

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.activityType = .fitness
        authorization = manager.authorizationStatus
    }

    func requestWhenInUseAuthorization() {
        manager.requestWhenInUseAuthorization()
    }

    func startUpdating() {
        manager.startUpdatingLocation()
    }

    /// Einmalige (fusionierte) Standortanforderung — zusätzlich zu den
    /// laufenden Updates, damit auch der erste Fix zügig kommt.
    func requestOneShot() {
        manager.requestLocation()
    }

    /// Berechtigung fragen + Updates starten (App-Start / Neu-Ermitteln).
    func refresh() {
        requestWhenInUseAuthorization()
        startUpdating()
        requestOneShot()
    }

    func stopUpdating() {
        manager.stopUpdatingLocation()
    }
}

extension LocationManager: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        if manager.authorizationStatus == .authorizedWhenInUse
            || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last, location.horizontalAccuracy >= 0 else { return }
        lastFix = LocationFix(
            point: GeoPoint(latitude: location.coordinate.latitude,
                            longitude: location.coordinate.longitude),
            timestamp: location.timestamp,
            accuracyMeters: location.horizontalAccuracy
        )
        lastError = nil
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        lastError = error.localizedDescription
    }
}
