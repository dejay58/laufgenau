# PLAN.md — RunningMaps (ehem. LaufGenau): exakte Rundlauf-Routen

Stand: 2026-12-28. Entscheidungen & Gedächtnis: siehe lokales Projektgedächtnis (außerhalb des Repos, FTP-Backup).

## 1. Zielbild

> Standort Wien, 07:00. Nutzer: „5,0 km, flach (< 50 m), möglichst
> Schotter/Waldweg, Hauptstraßen meiden." → App zeigt **3 Rundkurs-
> Vorschläge** mit Distanz (z. B. 5,02 km), Höhenprofil, Surface-Anteilen
> (60 % Schotter, 30 % Asphalt, 10 % unbekannt) und Verkehrsanteil.
> Pin an einen Parkweg gezogen → Strecke wird längs der Wege neu geroutet,
> alle Werte aktualisieren live. Start → Stimme: 50 m vor jeder Abbiegung
> „Links abbiegen", Warnung bei Abweichung, „Noch 500 m". Uhr zeichnet den
> Lauf auf (Phase 1) bzw. vibriert an Abbiegungen (Phase 2).

## 2. Karten & Routing: OSM statt Google (ADR-001)

| Kriterium | OpenStreetMap + eigene Engine | Google Maps Routes-API |
|---|---|---|
| Wald-/Schotterwege (surface) | ✅ Kernstärke | ❌ kaum |
| „Nur unbefestigt / nur Schotter" | ✅ über surface-Tags + Kostenprofile | ❌ nicht abbildbar |
| „Hauptstraße meiden (weich)" | ✅ Straf-Faktoren statt Verbot | ⚠️ nur Ausschluss |
| Rundkurs (loop) exakter Länge | ✅ eigene Generierung (s. §4) | ❌ kein Loop-Modus |
| Kosten | 0 € (public/self-hosted) | pro Request, Key nötig |
| Höhen | DEM (Copernicus/SRTM), Valhalla `elevation_interval` | Elevation-API (extra Kosten) |

**Stack-Vorschlag:** Anzeige: MapLibre GL (iOS) mit OSM-Vektorkacheln
(OpenFreeMap/MapTiler/Stadia, später eigener Tileserver). Routing hinter
`RoutingProvider`-Interface: Start mit öffentlichem Valhalla/OSRM bzw.
OpenRouteService, Ziel Selbst-Hosting (Valhalla- oder BRouter-Docker auf
kleinem VPS) — dann sind alle Kostenprofile frei einstellbar.
Valhalla kann bereits u. a. `use_hills=0` („Hügel vermeiden") und
Faktoren zum Bevorzugen/Meiden bestimmter Wege [Valhalla API].

## 3. Eingaben des Nutzers

- **Start:** aktueller GPS-Standort (Default) oder Karten-Pin/Homestead.
- **Distanz:** Slider/Eingabe, z. B. 5,0 km (± Korridor 0,5–1 %).
- **Höhenbudget:** „max. Höhenunterschied" — wir zeigen beides:
  Gesamtanstieg **und** Max−Min; Filter wahlweise auf beides (Default:
  Gesamtanstieg ≤ Wert **und** Spannweite ≤ Wert).
- **Oberfläche (Preset + Stärke):**
  - `Nur befestigt` (Asphalt/Pflaster bevorzugt, unbefestigt hart meiden)
  - `Nur Schotterweg` (compacted/gravel bevorzugt)
  - `Unbefestigt/Waldweg bevorzugt` (dirt/path/track)
  - `Gemischt` (Neutral)
- **Verkehr (Stärke-Slider, weich!):**
  - `Verkehrsarm bevorzugt`: Straf-Faktor auf trunk/primary/secondary +
    high maxspeed — wird nur genutzt, wenn es keinen flachen Umweg gibt.
  - `Stark meiden`: sehr hoher Faktor / faktisches Verbot außer Start/Ziel.
- Weitere Hebel später: Beleuchtung, „Wasser/Grün in der Nähe", Treppen meiden.

## 4. Wie der exakte Rundkurs entsteht (Kern-Algorithmus)

1. **Kandidaten erzeugen (Variantenvielfalt):**
   a) ORS/GraphHopper `round_trip` falls Engine es kann;
   b) eigenes Verfahren: 2–4 Zwischen-Wegpunkte auf Kreis/Ellipse in
      zufälliger Himmelsrichtung um den Start (Radius ≈ Ziel/2π·Korrektur
      fürs Straßennetz), Segmente per Routing-Engine verbinden;
   c) „Out-and-back"-Va
riante: ferner Punkt in eine Richtung, zurück zum Start.
2. **Distanz kalibrieren:** Skalierungsfaktor per Bisektion anpassen
   (Wegpunkte radial hinaus/rück), bis geroutete Länge im Korridor
   (Default ±0,5 %, z. B. 5,00 km → 4,975–5,025 km). Maximal ~8 Runden.
3. **Bewerten (Scoring):** jede Kandidatenrunde:
   - Distanzfehler (hartes Ziel, größtes Gewicht)
   - Höhenprofil: DEM-Sampling (z. B. Copernicus 30 m), Gesamtanstieg &
     Spannweite gegen Budget
   - Surface-Anteile aus OSM-Tags je Segment (asphalt / compacted=Schotter /
     dirt-unpaved / unbekannt) gegen Preset
   - Verkehrsanteil: % auf primary/trunk/secondary bzw. maxspeed ≥ 50
   - Kurven/Abbiegeanzahl, Anteil auf Wegen ohne Oberfläche
4. **Auswahl:** 3 beste, möglichst unterschiedliche Rundkurse anzeigen
   (Standardradius, Richtung, Form), mit allen Kennzahlen transparent.
5. **Kein Treffer im Korridor:** automatisch Präferenzen schrittweise
   lockern (Höhenbudget +10 m etc.) und Nutzer fragen, statt still zu
   verschlechtern.

## 5. Oberfläche bearbeiten (Editor)

- Karte mit Route; **Pins**: Start (fixierbar) + Zwischenpunkte.
- Pin ziehen → Segmente links/rechts werden neu geroutet (snap-to-path);
  Pin tippen/entfernen, „+ Wegpunkt" per Tippen auf Karte, Undo.
- Live-Badges: Distanz, Gesamtanstieg, Surface-Balken, Verkehrsanteil.
- Zielpunkt: „Auf exakt X km trimmen" — App schlägt kleine Schleife/
  Ellbogen-Abkürzung vor, bis geroutete Distanz stimmt.
- Jede Änderung versioniert; „Zurücksetzen" auf Generator-Vorschlag.

## 6. Lauf-Modus: Ansagen wie ein Navi

- Vorab Manöverliste aus der Routengeometrie (Richtungswechsel an
  Kreuzungen ≥ ~30°): Text + Distanz.
- CoreLocation (Background, akkurat), Fortschritt = nächster Punkt auf
  der Polyline (Suchfenster nach vorne), Distanz-zum-Ziel live.
- **Ansagen** (AVSpeechSynthesizer, deutsch, + Vibration/Haptik):
  „In 50 Metern links abbiegen", „Jetzt rechts", km-Zwischenstände,
  „Noch X Meter bis ins Ziel", bei Zielankunft Glückwunsch + Ist-Werte.
- **Off-Route:** > ~40 m Abstand für ~10 s → „Route verlassen, bitte
  zurück Richtung …" (kein Zwangs-Reroute; optional später Rückweg-
  Ansage zum nächsten Routenpunkt).
- Endfeinabgleich: Ist-Distanz weicht durch Abkürzungen ab → App sagt z. B.
  „Noch 120 m: einmal um den Block" oder zeigt Ziel-Schleife auf der Karte.
- Sperrbildschirm-/Kopfhörer-tauglich; große Pause-Stop-Taster.

## 7. Garmin Vivoactive 5 — ehrliche Zweistufigkeit (ADR-002)

- **Wahrheit:** VA5 kann keine nativen Courses/GPX-Routen. GPX-Export
  allein bringt **keine** Ansagen auf der Uhr.
- **Phase 1 (MVP):** Handy spricht, VA5 zeichnet parallel einen normalen
  Lauf auf (kein Connect-IQ nötig). Route zusätzlich als GPX/FIT teilbar.
- **Phase 2:** Eigene Connect-IQ-App auf der VA5 (Linie selbst zeichnen,
  Vibrations-Abbiegehinweise, Off-Route-Vibration, Restdistanz-Anzeige)
  + Übergabe der Kursdaten vom iPhone über Garmin Connect IQ Mobile SDK
  (via Garmin-Connect-App-Brücke). Lauf wird als normaler Lauf in
  Garmin Connect gespeichert. Aufwand: mittel-hoch, eigener Sub-Plan nötig.
- NICHT versprechen: direkte GPX-Übertragung wie bei Forerunner 965 etc.

## 8. Technik-Architektur (iOS nativ, sobald bestätigt)

- **App:** SwiftUI + MapLibre GL Native (OSM-Vektorstyles), CoreLocation,
  AVSpeechSynthesizer, SwiftData (lokale Routen), HealthKit optional.
- **Module:** `Map/RoutingProvider`, `RouteGenerator` (Kandidaten+
  Kalibrierung+Scoring), `ElevationService` (DEM), `RunEngine`
  (Fortschritt/Manöver/Off-Route/Voice), `Editor`, `GarminBridge`.
- **Backend (optional, austauschbar):** Docker-Compose mit Valhalla/
  BRouter + OSM-Extract AT-Wien/AT, DEM-Tiles. Public APIs nur zum Starten.
- **Web-Prototyp (falls gewählt):** Leaflet/MapLibre im Browser, gleiche
  Generator-Logik in TypeScript — dient zum Algorithmus-Testen in Wien,
  bevor Swift gebaut wird. Kein Ersatz fürs echte Hintergrund-GPS.

## 9. Verteilung: App Store vs. Direktinstallation

- **Ohne Apple Developer ($99/Jahr):** kostenlose Xcode-Signierung →
  nur ~7 Tage gültig, mühsam. Oder Web-PWA (kein Store), aber
  Hintergrund-GPS/Voice/Garmin-Bridge stark eingeschränkt.
- **Mit Apple Developer:** TestFlight (90 Tage, bis 10.000 Tester) oder
  Ad-hoc mit UDID (bis 100 Geräte) — für Eigengebrauch am bequemsten.
- **Empfehlung:** Code von Anfang an Store-tauglich bauen (keine privaten
  APIs), Verteilung erst nach MVP entscheiden. UDID-Direkt **nur** wenn
  es den Alltag wirklich erleichtert (TestFlight ist meist praktischer).

## 10. Meilensteine (nach Nutzerentscheidungen 2026-12-28)

- **M0 ✅ Gerüst + Prototyp-Beweis:** Repo-Struktur, Gedächtnis, Plan,
  XcodeGen, CI-Workflow, Garmin-Vertrag — plus Generator gegen echte
  OSM-Daten in Wien getestet (5/6 im Korridor, Details
  `docs/PROTOTYP_M0.md`).
- **M1 (teilweise ✅):** Standort-Manager + echte Rundkurs-Erzeugung in
  der App vorhanden. MapLibre-Kartenansicht ✅ gebaut (LaufMapView/RouteDetailView,
  Build 2); erster CI-Build + TestFlight-Upload ✅ (Build 1, VALID).
- **M2 (Logik ✅):** Generator + Kalibrierung + Höhen-Scoring +
  Manöver/RunEngine als Services mit Unit-Tests. Surface/Verkehr kommt
  verifiziert aus Valhalla `trace_attributes` (Details
  `docs/PROTOTYP_M0.md` §7) — `TraceAttributeScorer` ist eingebaut.
  Offen nur: Feinschliff der Preset-Gewichte gegen die OSRM-Routenwahl
  (eigene Engine/penalties ggf. später).
- **M3 ✅ (gebaut):** Editor mit zieh-/setzbaren Wegpunkten,
  Live-Kennzahlen, Höhenprofil, Trim-to-exact (RouteDetailView);
  Geräte-Test folgt mit Build 2.
- **M4 (Garmin, priorisiert):** VA5 Connect-IQ-App (Kurslinie zeichnen,
  Abbiege-Vibration, Off-Route, Restdistanz) + Mobile-SDK-Übertragung
  vom iPhone; Lauf als normaler Lauf in Garmin Connect.
- **M5:** Lauf-Modus Handy-Sprache (AVSpeechSynthesizer) + Off-Route.
- **M6:** Feinschliff: gespeicherte Routen, Favoriten, GPX-Export, Härtung.

## 11. Risiken & Grenzen

- OSM-`surface` lückenhaft → Anteile sind Schätzung (mit „unbekannt").
- DEM-Höhen ≠ echte Wegehöhe (Brücken/Tunnel) → Höhenbudget großzügig
  kommunizieren.
- Öffentliche Routing-APIs: Rate-Limits/Key; für Dauerbetrieb self-hosten.
- GPS-Genauigkeit: „genau" gilt für die geplante Strecke, Lauf-Ist kann
  abweichen (Distanzen durch Appen/Biegen) — App zeigt Ist vs. Plan.

## 12. Nächster Schritt

Offene Nutzer-Entscheidungen (s. Fragenchat): Startbasis (Web-Prototyp
vs. direkt nativ), Garmin-Priorität, Routing-Budget, Apple-Verteilung.
Danach: M0 starten und im Gedächtnis protokollieren.

## 13. Rundkurs-Algorithmus (Stand 2026-12-31, Version 0.6.4)

Die Rundkurs-Erzeugung wurde komplett neu aufgebaut, weil die alte Suche
praktisch jede echte Runde verworfen hat (Diagnose-Logs: 410 von 507
geprüften Kandidaten abgelehnt, davon fast alle wegen falsch erkannter
„Wende"/„Kreuzung").

**Neue Pipeline (`RouteGenerator` + `LoopGeometry`)**

1. **Ring aus Wegpunkten** um den Start (Start liegt auf dem Ring, kein
   Hin- und Rückweg). Mehrere Ringformen (4/5/6 Zwischenpunkte) und
   Richtungen (0°, 120°, 240°) laufen parallel.
2. **Radius-Kalibrierung** proportional zur gemessenen Länge; Ziel ist eine
   Runde, die ca. 4 % **länger** als die Zieldistanz ist.
3. **Stichweg-Entfernung** (`LoopGeometry.eraseSpurs`): Routing-Server
   erzeugen Stichwege, wenn ein Wegpunkt neben der Straße liegt. Diese
   Stichwege waren die Hauptquelle für „Kreuzung" und „Wende".
4. **Exaktes Kürzen** (`LoopGeometry.trimTail`) des Schwanzes auf die
   Zieldistanz — dadurch stimmt die Distanz auf wenige Meter, obwohl das
   Straßennetz nur grobe Längensprünge zulässt. Der Endabstand bleibt
   innerhalb der Nutzereinstellung.
5. **Ehrliche Prüfung**: Segmentweise Kreuzungserkennung
   (`selfIntersectionCount`) und Rücklauf-Erkennung (`retraceCount`,
   Gegenrichtung innerhalb 14 m) ersetzen die alte 3-m-Rasterprüfung und die
   „Wende ≥ 150°"-Regel. Zwei parallele Straßen 25 m auseinander gelten
   nicht mehr als Rücklauf; eine normale Straßenbiegung nicht mehr als Wende.
6. **Zwei Varianten je Routing-Lauf**: geschlossen (Ende am Start) und
   gekürzt. Bei Endabstand 0 m gewinnt die geschlossene Variante, bei
   größerem Endabstand die exakt gekürzte.

**Messwerte (echte Server, Swift-Prüfprogramm gegen Valhalla/OSRM)**

| Ort | Ziel | gültige Runden | Distanz | Ende vor Start |
|---|---|---|---|---|
| Prater Wien | 5 km | 2/2 | 5000 / 4981 m | 14 / 0 m |
| Bruck an der Leitha | 5 km | 2/2 | 5000 / 5000 m | 231 / 46 m |
| Innere Stadt Wien | 3 km | 2/2 | 3000 m | 190 / 280 m |
| Schönbrunn | 10 km | 2/2 | 9915 / 10000 m | 0 / 293 m |

Vorher: 0 gültige Runden bei denselben Vorgaben.

### 13.1 Nachbesserung 0.6.1 — warum auf dem Gerät trotzdem „keine Route"

Der Testflug-Log `…20261230-190956-656C7107.jsonl` (Build 23) zeigte
**0 von 42** Kandidaten akzeptiert. Ursachen und Gegenmaßnahmen:

| Ursache im Log | Gegenmaßnahme |
|---|---|
| `self_intersection` bei **jedem** Kandidaten, auch beim besten (5000 m, Endabstand 384 m, `retraces=0`) mit genau `x=1` | **Start-/Zielzone (120 m)** wird bei Kreuzung und Rücklauf ausgenommen. Eine Runde *muss* dort ankommen, wo sie startet; der Server kreuzt dabei zwangsläufig die eigene Anfahrt. Die Kreuzungsposition wird dafür exakt berechnet (Parameter auf beiden Segmenten), nicht segmentweise geschätzt. |
| `end_gap` 1104–2436 m bei gekürzten Varianten | Kürzen bleibt, aber die Überlänge wird auf 4 % bzw. 85 % des Endabstands begrenzt (unverändert) — und die Akzeptanz greift jetzt schon bei der ersten sauberen Variante. |
| Ringe 1,6–2,5× zu lang (8174–12 597 m bei Ziel 5000) → Budget von 6 Aufrufen vor der Konvergenz verbraucht | Startradius mit Erfahrungsfaktor **1,45** (geroutete Länge ≈ 1,45 × Ringumfang), Ringformen 5/4/6/7 mit Budget 3/2/1/1, harte Obergrenze **7 Aufrufe**. |
| `server_busy_429` ×5, `url_error_-1004` ×6, `timeout` ×2 → letzter Batch komplett leer | Gemeinsames **Drossel-Gate** (nach 429 warten *alle* Anfragen 2 s), `maxRetries` 2, Aufruf-Zeitlimit 8 s, Wiederholungsbudget 11 s; nach zwei Fehlern eines Dienstes übernimmt der andere (Budget je Dienst geteilt). |
| Suchzeit lief auf über 200 s | Hartes Zeitbudget: 20 s je Suche, 35 s gesamt inkl. Nachbatches. |
| 10-km-Runde mit 9824 m (1,8 % Abweichung) verworfen | Zielkorridor = 2 % der Distanz, mindestens ±25 m, höchstens **±250 m** (vorher starr ±100 m). Bei 5 km bleibt es bei ±100 m. |

**Messwerte 0.6.1** (Swift-Prüfprogramm, echte Server, App-Standard
`[.osrm, .valhalla]`):

| Ort | Ziel | gültige Runden | Distanz | Ende vor Start |
|---|---|---|---|---|
| Prater Wien | 5 km | 2/2 | 5000 / 5000 m | 162 / 200 m |
| Bruck an der Leitha | 5 km | 2/2 | 5000 / 5000 m | 231 / 46 m |
| Bruck, Endabstand 0 | 5 km | 1/1 | 5046 m | 0 m (geschlossen) |
| Innere Stadt Wien | 3 km | 2/2 | 3000 m | 240 / 224 m |
| Schönbrunn | 10 km | 2/2 | 9851 / 9824 m | 0 m |
| Prater, Endabstand 0 | 5 km | 1/1 | 4985 m | 0 m |

### 13.2 Nachbesserung 0.6.2 — der Blocker war der Rückweg, nicht die Geometrie

Log der Geräte-Sitzung `BA898521…` (Build 24, 19:44:13–19:44:56Z): 54
Geometrieprüfungen, alle verworfen — aber **keine einzige mehr wegen einer
Kreuzung in der Start-/Zielzone**. Die gekürzten Varianten waren geometrisch
sauber (`x=0`, `retraces=0`, exakt 5000,00 m) und scheiterten nur am
**Endabstand**: 315,64 / 348,69 / 384,11 / 473,42 / 514,05 / 548,88 m bei
erlaubten 300 m.

| Ursache | Gegenmaßnahme |
|---|---|
| „Auf 5000 m kürzen" ≠ „nah am Start enden". 68 m früher geschnitten (Länge 4932 m, noch im ±100-m-Korridor) wäre der Abstand kleiner gewesen. | `LoopGeometry.trimTailNearStart`: sucht im Korridor `Ziel ± Toleranz` den **startnächsten** Schnitt (Abstand schlägt Genauigkeit). Zusätzliche Variante neben dem exakten Schnitt. |
| Ein Netzfehler kostete 10 s und fraß das Budget des anderen Dienstes | `requestTimeout` 5 s, `retryBudget` 5 s (vorher 8/11 s) |
| 315 m statt 300 m → „keine Route" | **Weicher Endabstand:** `relaxedLoopEndToleranceMeters = 1,6 × Wunsch (min. +150 m, max. 1200 m)`; bei Endabstand 0 m bleibt es streng. Kandidaten im engen Korridor werden zuerst gelistet, die mit längerem Rückweg danach (nach Abstand sortiert). Die App zeigt den Endabstand an. |

**Messung 0.6.2** (Swift-Prüfprogramm, echte Server, App-Standard):

| Fall | Runden | Ergebnis |
|---|---|---|
| Bruck 5 km / 300 m | 2 | 5000 m (231 m) / 5000 m (46 m) |
| Bruck 5 km / 0 m | 1 | 5046 m (geschlossen) |
| Bruck 10 km / 300 m | 1 | 10167 m (225 m) |
| Prater 5 km / 300 m | 2 | 4985 m (0 m) + 5000 m (403 m, weich) |
| Innere Stadt 3 km / 300 m | 2 | 3000 m (240 m) / 3000 m (224 m) |
| Schönbrunn 10 km / 300 m | 2 | 9851 m (0 m) / 9824 m (0 m) |

**6 von 6** Fällen liefern mindestens eine Runde im engen Endabstand.

### 13.3 Erfolg auf dem Gerät (Build 25) und Klartext-Labels (0.6.3)

Log `runningmaps-diagnostics-20261231-061220-1E7C6C8C.jsonl` (Sitzung
`7A1D043E…`, 05:12:07–05:12:20Z): **3 Ergebnisse, 23 Routing-Aufrufe, 0 Fehler**,
erste Kandidaten nach 3,3 s. Genau die neue Logik griff:

| Richtung | Schnitt auf exakt 5000 m | startnaher Schnitt | Ergebnis |
|---|---|---|---|
| 120° | 5000 m, Rückweg 303,5 m → verworfen | 5052 m, Rückweg **252 m** | angenommen |
| 180° | 5000 m, Rückweg 305,2 m → verworfen | 5047 m, Rückweg **261 m** | angenommen |
| 300° | 5000 m, Rückweg 20,7 m | — | angenommen |
| 0° | geschlossen 4993 m, Rückweg 0 m | — | angenommen |

### 13.4 Höhenbudget war die letzte harte Kante (0.6.4)

Log `…20261231-062534-6D78EB4.jsonl` (Sitzung `6C535C81…`, 10 km, Toleranz 200,
Endabstand 300, Höhenbudget 50/50): zwei **vollkommen gültige** Runden gefunden
und dann verworfen:

| Runde | Länge | Endabstand | Anstieg | Höhenunterschied |
|---|---|---|---|---|
| 1 | 10000,00 m | 299,45 m | **87,40 m** | 57,75 m |
| 2 | 9885,26 m | 0,00 m | **51,00 m** | 38,20 m |

Runde 2 scheiterte an **einem Meter** (51 statt 50) → „keine Route".
**Nutzerentscheidung 2026-12-31:** Es zählt **nur der Höhenunterschied**
(höchster minus tiefster Punkt). Die Summe aller Bergauf-Meter („Anstieg")
wird weiter angezeigt, aber nicht mehr als Grenze benutzt — sie hängt an der
Zahl der Wellen und am DEM-Rauschen, nicht an der Steilheit. Damit wäre die
9,9-km-Runde mit 38 m Höhenunterschied (und 51 m Anstieg) sofort gültig gewesen.

Gegenmaßnahmen: `elevationToleranceMeters = max(10 m, 15 %)` auf den
Höhenunterschied, `RouteRequest.elevationWithinBudget/Tolerance`, und eine
dreistufige Auswahl in `ContentView`: (1) im Budget, (2) Budget + Toleranz,
(3) notfalls die flachste gefundene Runde — **in beiden Ausnahmefällen mit
sichtbarem Hinweis** über der Liste („Keine Runde unter 50 m Höhenunterschied
gefunden …"). Ereignisse: `elevation_tolerance_used`, `elevation_relaxed_used`.

**0.6.3 — deutsche Klartext-Labels:** `surfaceLabel(for:)` übersetzt die rohen
Valhalla/OSM-Oberflächen-Tags (`paved_smooth` → „Asphalt glatt", `paved` →
„Asphalt/Beton", `compacted` → „wassergebundene Decke", `gravel` → „Schotter",
`unpaved` → „unbefestigt", `paved_rough` → „Asphalt rau (Flickwerk)" …).
„Spannweite" heißt in der App jetzt **„Höhenunterschied"** (höchster minus
tiefster Punkt) und ist vom **Anstieg** (Summe aller Bergauf-Meter) abgegrenzt.

Zusätzlich geprüft: Fällt OSRM komplett aus (`url_error_-1`, im Sandkasten
reproduziert), liefert der Valhalla-Fallback in 3,9 s drei gültige 5-km-Runden.
