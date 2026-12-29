import Foundation
import Security

/// Nicht geheime FTP-Einstellungen und der Intervall werden getrennt von den
/// Routeneinstellungen gespeichert. Benutzername und Passwort bleiben im Keychain
/// und werden weder in UserDefaults noch in das Log geschrieben.
struct FTPSettingsSnapshot: Sendable {
    var host: String
    var port: Int
    var username: String
    var password: String
    var remoteDirectory: String
    var useFTPS: Bool
    var automaticUpload: Bool
    var intervalMinutes: Int
}

@MainActor
final class DiagnosticSettingsStore: ObservableObject {
    static let shared = DiagnosticSettingsStore()

    private struct StoredSettings: Codable {
        var host: String
        var port: Int
        var remoteDirectory: String
        var useFTPS: Bool
        var automaticUpload: Bool
        var intervalMinutes: Int
    }

    private let defaults = UserDefaults.standard
    private let storageKey = "runningmaps.diagnostics.settings.v1"
    private let lastSuccessfulUploadKey = "runningmaps.diagnostics.lastSuccessfulUpload.v1"
    private let keychainService = "com.laufgenau.app.diagnostics"
    private let keychainUsernameAccount = "ftp-username"
    private let keychainPasswordAccount = "ftp-password"
    static let defaultRemoteDirectory = "/RunningMaps/diagnose/"

    @Published var host = ""
    @Published var port = 21
    @Published var username = ""
    @Published var password = ""
    @Published var remoteDirectory = defaultRemoteDirectory
    @Published var useFTPS = true
    @Published var automaticUpload = false
    @Published var intervalMinutes = 15
    /// Persistierter Zeitpunkt des letzten tatsächlich erfolgreichen Uploads.
    /// Der Wert enthält keine Zugangsdaten und bleibt nach einem App-Neustart sichtbar.
    @Published var lastSuccessfulUploadDate: Date?

    var lastSuccessfulUploadText: String {
        guard let lastSuccessfulUploadDate else { return "Noch kein erfolgreicher Upload" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: lastSuccessfulUploadDate)
    }

    var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
            && (1...65_535).contains(port)
    }

    init() {
        if let data = defaults.data(forKey: storageKey),
           let stored = try? JSONDecoder().decode(StoredSettings.self, from: data) {
            host = stored.host
            port = min(65_535, max(1, stored.port))
            let normalizedDirectory = stored.remoteDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            // Build 8 noch den alten Hauptordner gespeichert. Diagnose-Dateien
            // gehören seit diesem Fix in einen eigenen, klar trenbaren Ordner.
            remoteDirectory = normalizedDirectory.isEmpty
                || normalizedDirectory == "/RunningMaps/"
                || normalizedDirectory == "/RunningMaps"
                ? Self.defaultRemoteDirectory
                : normalizedDirectory
            useFTPS = stored.useFTPS
            automaticUpload = stored.automaticUpload
            intervalMinutes = min(1_440, max(1, stored.intervalMinutes))
        }
        username = loadKeychainValue(account: keychainUsernameAccount) ?? ""
        password = loadKeychainValue(account: keychainPasswordAccount) ?? ""
        if let timestamp = defaults.object(forKey: lastSuccessfulUploadKey) as? NSNumber {
            lastSuccessfulUploadDate = Date(timeIntervalSince1970: timestamp.doubleValue)
        }
    }

    /// Wird nur nach einem erfolgreich abgeschlossenen Server-Upload aufgerufen.
    func markUploadSucceeded(date: Date = Date()) {
        lastSuccessfulUploadDate = date
        defaults.set(date.timeIntervalSince1970, forKey: lastSuccessfulUploadKey)
    }

    func snapshot() -> FTPSettingsSnapshot {
        FTPSettingsSnapshot(
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            remoteDirectory: remoteDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
            useFTPS: useFTPS,
            automaticUpload: automaticUpload,
            intervalMinutes: intervalMinutes
        )
    }

    /// Speichert nicht geheime Felder und Keychain-Werte getrennt. Leere
    /// Benutzername-/Passwortfelder löschen den jeweiligen Keychain-Eintrag.
    @discardableResult
    func save() -> String? {
        if !username.isEmpty, !saveKeychainValue(username, account: keychainUsernameAccount) {
            return "Der Benutzername konnte nicht im Keychain gespeichert werden."
        }
        if username.isEmpty, !deleteKeychainValue(account: keychainUsernameAccount) {
            return "Der bisher gespeicherte Benutzername konnte nicht gelöscht werden."
        }
        if !password.isEmpty, !saveKeychainValue(password, account: keychainPasswordAccount) {
            return "Das Passwort konnte nicht im Keychain gespeichert werden."
        }
        if password.isEmpty, !deleteKeychainValue(account: keychainPasswordAccount) {
            return "Das bisher gespeicherte Passwort konnte nicht gelöscht werden."
        }
        port = min(65_535, max(1, port))
        intervalMinutes = min(1_440, max(1, intervalMinutes))
        let stored = StoredSettings(
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            remoteDirectory: remoteDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
            useFTPS: useFTPS,
            automaticUpload: automaticUpload,
            intervalMinutes: intervalMinutes
        )
        guard let data = try? JSONEncoder().encode(stored) else {
            return "Die FTP-Einstellungen konnten nicht gespeichert werden."
        }
        defaults.set(data, forKey: storageKey)
        return nil
    }

    private func keychainQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
    }

    private func loadKeychainValue(account: String) -> String? {
        var query = keychainQuery(account: account)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private func saveKeychainValue(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query = keychainQuery(account: account)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    private func deleteKeychainValue(account: String) -> Bool {
        let status = SecItemDelete(keychainQuery(account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
