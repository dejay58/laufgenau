# PROTOTYP_M0 — Generator-Beweis mit echten OSM-Daten (Wien, 2026-12-28)

Skript: `prototype/route_generator_proto.py` · Rohdaten: `prototype/results/`
(GPX der besten Runden: `beste_prater.gpx`, `beste_schoenbrunn.gpx`).
Endpunkte (Prototyp, kleines Volumen): OSRM-Fußserver
`routing.openstreetmap.de/routed-foot`, Höhen: Valhalla public `/height`.

## Ergebnis: 5,00 km Rundkurs ab Haustür

| Start | Richtung | Geroutete Länge | Fehler | Iterationen | Anstieg roh | Anstieg geglättet | Spannweite |
|---|---|---|---|---|---|---|---|
| Prater | 30° | 5.022,8 m | +22,8 m | 6 | 119,0 m | 44,2 m | 23,0 m |
| Prater | 150° | 5.016,4 m | +16,4 m | 8 | 113,0 m | 51,4 m | 31,0 m |
| Prater | 270° | **4.994,3 m** | **−5,7 m** | 6 | 92,0 m | 28,0 m | 21,0 m |
| Schönbrunn | 30° | 4.256,5 m | −743,5 m ❌ | 8 | 65,0 m | 28,2 m | 55,0 m |
| Schönbrunn | 150° | 5.017,1 m | +17,1 m | 5 | 87,0 m | 60,6 m | 57,0 m |
| Schönbrunn | 270° | 5.022,4 m | +22,4 m | 4 | 54,0 m | **7,8 m** | 18,0 m |

**5 von 6 Kandidaten landen im ±0,5 %-Korridor (±25 m).**

## Erkenntnisse (fließen in M2 ein)

1. **DEM-Rauschen:** Roher kumulierter Anstieg ist im flachen Prater
   ~100 m — unbrauchbar als Budget-Maß. Pflicht: Höhen geglättet
   (Moving Average) + Anstiegsschwelle; Budget auf geglätteten Anstieg
   **und** Spannweite prüfen (so in Swift-`ElevationStats` umgesetzt).
2. **Bisektions-Sprünge:** In Schönbrunn wechselte die Route bei
   Skalenänderung 0,998→1,008 zwischen Wegenetzen (4.247 ↔ 6.137 m).
   Gegenmaßnahmen: mehrere Richtungen/Formen, Best-so-far behalten,
   bei Nichtkonvergenz neue Seeds; großzügigerer Fallback-Korridor ±1 %.
3. **Scoring-Reihenfolge:** Die „distanznächste" Schönbrunn-Runde
   (5.017 m) hat 60,6 m Anstieg (Budget 50 gerissen); die 270°-Runde
   (5.022 m, 7,8 m) ist trotz +22 m die bessere. → harten Budget-Check
   *vor* Distanzfehler ranken.
4. **Kosten:** ~6 Geroutungen pro Kandidat nötig → für 3 Kandidaten
   ≈ 18–25 Requests. Gegen öffentliche Limits OK; später cachen/self-hosten.
5. **Surface/Verkehr noch offen:** OSRM-Fuß liefert keine Surface-/
   Straßenklassen-Attribute. Kandidaten für M2: Valhalla
   `trace_attributes`, Overpass-Abgleich entlang der Route, oder eigene
   Engine. Bis dahin zeigt die App Surface-Anteile als „unbekannt"
   statt zu raten (Ehrlichkeits-Prinzip).
6. Anfangsfehler im Prototyp (OSRM-Geometrie ist standardmäßig
   Polyline-String, nicht GeoJSON) per `geometries=geojson` behoben —
   im Gedächtnis als Fehler-Eintrag vermerkt.

## 7. Surface/Verkehr gelöst: Valhalla trace_attributes (2026-12-28)

Frage war: Woher bekommt die App echte Surface-/Straßenklassen-Anteile?
Antwort (empirisch verifiziert): Valhalla `trace_attributes` liefert pro
OSM-Edge `surface` + `road_class`; die Edge-Länge ist die Summe von
`shape_attributes.length[begin_shape_index..<end_shape_index]`.
⚠️ **Fallstrick gefunden:** `lengths` ↔ `edges` ist NICHT 1:1 — naives
Zippen ergab falsche Anteile (74,9 % statt 100 %). Mit Index-Slicing
stimmt die Summe exakt mit der Route überein.

Ergebnis auf der Prater-Prototyproute (4,99 km OSRM):
`paved_smooth` 88,7 % · `paved` 11,3 % · busy (`secondary`) 5,1 % ·
Road-Class: service_other 56,5 %, residential 38,4 %.
Hinweis: Die getriggerte Snap-Länge (4,81 km) weicht ~3,7 % von der
OSRM-Länge ab — Anteile sind daher Näherungen, fürs Ranking aber
ausreichend. In Swift: `TraceAttributeScorer` (+ Unit-Test auf die
Index-Logik). Damit ist M2-Scoring vollständig aus OSM speisbar:
Distanz (OSRM) + Höhe (Valhalla/DEM) + Surface/Verkehr (trace_attributes).
