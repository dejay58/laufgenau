import Foundation

/// Sichtbare Kartenbasis. „Satellit hybrid“ kombiniert Satellitenbilder
/// mit den transparenten Esri-Layern für Straßen und Beschriftungen.
enum MapStyle: String, CaseIterable, Codable, Equatable, Sendable {
    case standard
    case satelliteHybrid

    var titleDE: String {
        switch self {
        case .standard: return "Karte"
        case .satelliteHybrid: return "Satellit hybrid"
        }
    }

    var iconName: String {
        switch self {
        case .standard: return "map"
        case .satelliteHybrid: return "globe.americas"
        }
    }

    var styleURL: URL {
        switch self {
        case .standard:
            return URL(string: "https://tiles.openfreemap.org/styles/liberty")!
        case .satelliteHybrid:
            return Self.makeSatelliteHybridStyleURL()
        }
    }

    /// MapLibre kann einen Style aus einer lokalen JSON-Datei laden. So
    /// brauchen wir keinen zusätzlichen API-Key und keine Bundle-Ressource.
    /// Die beiden Reference-Layer sind transparente Esri-Tiles: erst
    /// Satellit, dann Straßen, danach Orte/Grenzen.
    private static func makeSatelliteHybridStyleURL() -> URL {
        let json = """
        {
          "version": 8,
          "name": "RunningMaps Satellite Hybrid",
          "sources": {
            "runningmaps-satellite": {
              "type": "raster",
              "tiles": [
                "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}"
              ],
              "tileSize": 256,
              "attribution": "Satellitenbilder © Esri, Maxar, Earthstar Geographics"
            },
            "runningmaps-transportation": {
              "type": "raster",
              "tiles": [
                "https://server.arcgisonline.com/ArcGIS/rest/services/Reference/World_Transportation/MapServer/tile/{z}/{y}/{x}"
              ],
              "tileSize": 256,
              "attribution": "Straßen © Esri"
            },
            "runningmaps-places": {
              "type": "raster",
              "tiles": [
                "https://server.arcgisonline.com/ArcGIS/rest/services/Reference/World_Boundaries_and_Places/MapServer/tile/{z}/{y}/{x}"
              ],
              "tileSize": 256,
              "attribution": "Orte und Grenzen © Esri"
            }
          },
          "layers": [
            {
              "id": "runningmaps-satellite-layer",
              "type": "raster",
              "source": "runningmaps-satellite"
            },
            {
              "id": "runningmaps-transportation-layer",
              "type": "raster",
              "source": "runningmaps-transportation"
            },
            {
              "id": "runningmaps-places-layer",
              "type": "raster",
              "source": "runningmaps-places"
            }
          ]
        }
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("runningmaps-satellite-hybrid.json")
        do {
            try json.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return URL(string: "https://tiles.openfreemap.org/styles/liberty")!
        }
    }
}
