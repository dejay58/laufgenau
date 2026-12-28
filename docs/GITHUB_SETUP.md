# GITHUB_SETUP — Bauen ohne Mac: GitHub Actions → TestFlight

Stand: 2026-12-28. Nutzerentscheidung: „Das ganze wird über github gebaut,
ohne Mac" + „läuft über github dann in testflight".

## Ablauf (Zielbild)

```
Push → GitHub Actions (macOS-Runner) → xcodegen (project.yml)
     → xcodebuild → Archiv/Signierung → Upload → TestFlight-App → iPhone
```

## Einmalige Einrichtung (Reihenfolge)

1. **GitHub-Zugangsdaten** vom Nutzer entgegennehmen (Pat/SSH-Key in
   Passwortmanager, nie im Klartext ins Repo — GEDAECHTNIS §4/ADR-004).
   Repo `laufgenau` anlegen, diesen Ordner als Repo-Root pushen
   (`.github/workflows/ios-ci.yml` wird automatisch erkannt).
2. **Apple Developer Program** (99 $/Jahr) — Anmeldung geht im Browser/
   iPhone (Apple-Dev-App), kein Mac nötig. Damit: App-Record in
   App-Store-Connect anlegen (Bundle-ID `com.laufgenau.app` muss dazu
   passen) + API-Key (App Store Connect → Users and Access → API Keys,
   Rolle „App Manager") erzeugen.
3. **Secrets in GitHub** (Settings → Secrets and variables → Actions):
   `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`,
   `APP_STORE_CONNECT_API_KEY` (.p8-Inhalt), plus Signing-Secret
   (`APPLE_CERTIFICATE_P12`, `APPLE_CERTIFICATE_PASSWORD`,
   `PROVISIONING_PROFILE`) für den Archiv-Schritt.
4. **Workflow starten:** Actions → „iOS CI → TestFlight" → Run workflow
   mit `upload_testflight = true`. Der Archiv/Upload-Schritt ist in der
   YAML als TODO(M1) markiert und wird beim ersten echten Lauf mit
   den echten Secrets vervollständigt (Signing lässt sich seriös erst
   mit vorhandenem Developer-Konto finalisieren).

## Kosten-/Limit-Hinweise (ehrlich)

- **Private Repos:** macOS-Actions-Minuten zählen **×10** aufs Kontingent.
  Compile-Checks nur auf `main`-Pushs; nicht bei jedem kleinen Commit
  einen Vollbuild jagen. Öffentliches Quellcode-Repo = mehr Minuten,
  dafür keine Geheimnisse im Code (Secrets sind in GitHub sicher).
- Erstkontakt mit Apple-Signing in CI ist der statistisch häufigste
  Fehlerpunkt (Zertifikat/Profil/Arc). Der erste TestFlight-Lauf ist
  daher als Einrichtungs-Runde einzuplanen, nicht als „fertig".

## Parallel: Garmin-Entwicklerkonto

- Kostenlos: connect.garmin.com → Developer Programs → Connect IQ.
  Liefert die App-UUID für `garmin/connectiq/manifest.xml` (dort als
  TODO markiert) und Zugriff auf SDK/Store. iOS-Mobile-SDK wird in M4
  ins iPhone-Projekt eingebunden (CocoaPods/SPM — Details beim M4-Start).

## Ablage & Budget

- Secrets: nur als GitHub-Secrets / Passwortmanager, **nie** im Repo.
- Repo-/Ordnerbudget 125 MB bleibt (GEDAECHTNIS §6); `.gitignore`
  schließt Builds, `.env` und große Daten (→ FTP-Auslagerung später).
