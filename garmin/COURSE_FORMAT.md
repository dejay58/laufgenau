# COURSE_FORMAT — Vertrag Handy (iOS) ↔ Vivoactive 5 (Connect IQ)

Festgenagelt am 2026-12-28 (Nutzerentscheidung: Connect-IQ-Uhren-App wird
sofort priorisiert). Beide Seiten implementieren exakt dieses Format.
Quelle der Wahrheit im Code: `ios/.../GarminCourseEncoder.swift` und
`garmin/connectiq/source/CourseView.mc`.

## Übertragung

- Kanal: Garmin Connect IQ Mobile SDK (iPhone-App ↔ Garmin Connect App ↔ Uhr).
- Nachricht: `course`, als Dictionary mit vier Schlüsseln, **nur Zahlen/Strings**.
- Nach Empfang antwortet die Uhr mit `courseAck` (id + Empfangspunkte-Anzahl).

## Schlüssel

| Schlüssel   | Typ    | Bedeutung |
|-------------|--------|-----------|
| `id`        | String | Kurs-Id, aus Geometrie gehasht (`lg-<hash>`). Gleiche Route = gleiche Id. |
| `totalM`    | Number | Gesamtlänge in Metern (Integer). |
| `points`    | Array<Number> | Flach: `[latE6, lonE6, cumM, …]` je Punkt. lat/lon × 1e6 gerundet, cumM = kumulierte Distanz ab Start in m. **Max. 500 Punkte** (Vereinfachung auf Handyseite, Abbiegepunkte bleiben erhalten). |
| `turns`     | Array<Number> | Flach: `[pointIndex, dirCode, …]`. pointIndex = Index in der vereinfachten Punktliste. |

## Richtungs-Codes (dirCode)

| Code | Bedeutung |
|------|-----------|
| 0 | geradeaus (nur falls ausdrücklich angesagt) |
| 1 | links |
| 2 | rechts |
| 3 | scharf links |
| 4 | scharf rechts |
| 5 | kehrt |
| 6 | Ziel |

## Verhalten auf der Uhr (Zielbild M4)

- **Fortschritt:** nur im Suchfenster *vor* der letzten gematchten Position
  matchen; liefert Restdistanz (`totalM` − Fortschritt).
- **Abbiegehinweis:** ~50 m vor jedem Turn-Punkt: Vibration + Pfeil +
  „Links in 50 m".
- **Off-Route:** > ~40 m Abstand zur Linie für ~10 s → Vibrationsalarm +
  Banner, Wiederholung alle ~30 s; Rückkehr → „wieder auf Kurs".
- **Start:** erste Position > ~100 m vom Kursstart → Hinweis „Nicht am
  Start", Fortschritt ab nächstem Punkt.
- **Ziel:** > 90 % Fortschritt und < ~30 m zum Endpunkt → „Kurs geschafft".
- **Aufzeichnung:** normaler Lauf via ActivityRecording → landet in
  Garmin Connect wie jeder Lauf (Strava etc. unverändert).
- **Kompasslos:** VA5 hat kein MapView — Linie selbst zeichnen (heading-up),
  Zoom per Knopfdruck. Kein Ton auf der Uhr, nur Vibration.

## Bekannte Grenzen

- VA5 hat **keine nativen Courses** (ADR-002) — diese App *ist* der Ersatz.
- Nachrichtengrößen-Limit des Mobile-SDK beachten: bei 500 Punkten × 3
  Zahlen kann ggf. in 2 Pakete (Sequenznummer `seq`/`of`) gesplittet
  werden — in M4 vor dem ersten echten Test verifizieren, Format bleibt gleich.
