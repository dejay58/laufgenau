import SwiftUI

/// Einmaliges Einrichten des FTP-Ziels. Benutzername und Passwort werden beim
/// Speichern in den Keychain geschrieben und nicht in UserDefaults oder im Repo abgelegt.
struct DiagnosticSettingsView: View {
    @ObservedObject var store: DiagnosticSettingsStore
    var onSaved: () -> Void

    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("FTP-Server") {
                    TextField("Host", text: $store.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Port", value: $store.port, format: .number)
                    TextField("Benutzername", text: $store.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Passwort", text: $store.password)
                    TextField("Zielordner", text: $store.remoteDirectory)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("Standard: /RunningMaps/diagnose/. Der Ordner wird beim Upload bei Bedarf angelegt.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Verbindung", selection: $store.useFTPS) {
                        Text("FTPS (explizit, empfohlen)").tag(true)
                        Text("FTP ohne TLS (unsicher)").tag(false)
                    }
                    if !store.useFTPS {
                        Text("FTP ohne TLS überträgt Passwort und Logs unverschlüsselt. Nur verwenden, wenn der Server FTPS nicht unterstützt.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Section("Automatischer Upload") {
                    Toggle("Regelmäßig hochladen", isOn: $store.automaticUpload)
                    Stepper("Intervall: \(store.intervalMinutes) Min.", value: $store.intervalMinutes, in: 1...60)
                    Text("Der Upload läuft bei aktivierter Option im aktiven App-Zustand; nach jeder Routenerzeugung und auf Knopfdruck ist ein Upload ebenfalls möglich. iOS kann Hintergrunduploads pausieren.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button("Einstellungen speichern") {
                        if let error = store.save() {
                            message = error
                        } else {
                            message = ""
                            onSaved()
                        }
                    }
                    if !store.isConfigured {
                        Text("Für den Upload werden Host, Benutzername und Passwort benötigt. Die übrigen Felder können auch später ergänzt werden.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !message.isEmpty {
                        Text(message)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("Diagnose & FTP")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
