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
   Passwortmanager, nie im Klartext ins Repo — lokales Gedächtnis §4/ADR-004).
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
- Repo-/Ordnerbudget 125 MB bleibt (lokales Gedächtnis §6); `.gitignore`
  schließt Builds, `.env` und große Daten (→ FTP-Auslagerung später).

## Update 2026-12-28: Repo öffentlich + Runner-Fallback
- Repo-Sichtbarkeit: öffentlich gewünscht (Einstellungen → Danger Zone →
  "Make public"; Direktlink: github.com/dejay58/laufgenau/settings).
  Vor dem Öffentlichstellen: Secret-Scan sauber (keine Keys im Code —
  Secrets gehören nur in GitHub-Secrets). Öffentliche Repos bekommen
  Standard-Runner-Minuten kostenlos.
- Runner: `macos-14` ist retired (Jobs sofort cancelled). Neu: Primär
  `macos-latest`, bei Abbruch/Fehler automatisch Fallback `macos-15`
  (anderer Pool). Gemeinsame Schritte in
  `.github/actions/build-app/action.yml`.
- Apple-Developer-Anmeldung (für TestFlight): https://developer.apple.com/programs/enroll/
  Danach API-Keys unter https://appstoreconnect.apple.com/access/api

## Update 2026-12-28 (2): Signing steht, TestFlight-Schritt implementiert
- Verifiziert: Apple-Distribution-Cert (OID 6.1.4) paart mit unserem
  Schlüssel; Profil `LaufGenau` (UUID 5349f9d1-...) enthält genau dieses
  Cert, App-ID + Team stimmen. `.p12` + Base64-Werte lokal in `certs/`
  (gitignored) erzeugt.
- Workflow-Schritt "Archiv bauen + zu TestFlight hochladen" ist jetzt
  implementiert (Keychain-Import, manueller Archive/Export mit
  Profil `LaufGenau`, Upload via fastlane pilot + API-Key-JSON).
  Aktivierung nur per manuellem Start mit upload_testflight=true.
- Noch fehlende Secrets (vom Nutzer zu erzeugen):
  `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`,
  `APP_STORE_CONNECT_API_KEY` (.p8-PEM) — plus App-Record in App Store
  Connect (New App, Bundle-ID com.laufgenau.app, SKU laufgenau001).
- Vorhanden/lokal bereit: APPLE_CERTIFICATE_P12_B64,
  APPLE_CERTIFICATE_PASSWORD, APPLE_PROVISIONING_PROFILE_B64.
