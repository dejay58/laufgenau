import Foundation
import FTPClient
import FTPClientCore

enum FTPLogUploadError: LocalizedError {
    case notConfigured
    case invalidRemoteDirectory

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Bitte zuerst Host, Benutzername und Passwort in den FTP-Einstellungen eintragen."
        case .invalidRemoteDirectory:
            return "Der FTP-Zielordner enthält ungültige Pfadbestandteile."
        }
    }
}

/// Upload der lokalen JSONL-Diagnose über explizites FTPS (Standard) oder,
/// nach ausdrücklicher Auswahl in der UI, unverschlüsseltes FTP. Es gibt keinen
/// automatischen Fallback von FTPS auf Klartext.
struct FTPLogUploader {
    func upload(settings: FTPSettingsSnapshot, requestID: String? = nil) async throws -> String {
        guard !settings.host.isEmpty,
              !settings.username.isEmpty,
              !settings.password.isEmpty,
              (1...65_535).contains(settings.port) else {
            throw FTPLogUploadError.notConfigured
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let remoteFilename = "runningmaps-diagnostics-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).jsonl"
        let data: Data
        do {
            data = try Data(contentsOf: DiagnosticLogger.shared.logURL())
        } catch {
            recordFailure(error, settings: settings, requestID: requestID)
            throw error
        }

        let configuration = makeConfiguration(for: settings)
        let client = FTPClient(configuration: configuration)
        var verifiedAfter426 = false
        do {
            try await client.connect()
            try await selectRemoteDirectory(settings.remoteDirectory, client: client)
            do {
                try await client.uploadData(data, remotePath: remoteFilename)
            } catch {
                // Manche Server senden 426 erst nach dem vollständigen Speichern,
                // weil der TLS-Datenkanal nicht sauber geschlossen wurde. Erst eine
                // unabhängige Größenprüfung darf das als Erfolg werten; ein
                // blindes Wiederholen würde sonst doppelte Dateien erzeugen.
                if is426(error),
                   await remoteFileHasSize(
                    configuration: configuration,
                    remoteDirectory: settings.remoteDirectory,
                    remotePath: remoteFilename,
                    expectedSize: data.count
                   ) {
                    verifiedAfter426 = true
                } else {
                    throw error
                }
            }
            await client.disconnect()
            DiagnosticLogger.shared.record(
                category: .upload,
                event: "upload_succeeded",
                requestID: requestID,
                fields: [
                    "remote_file": remoteFilename,
                    "bytes": String(data.count),
                    "transport": transportName(for: settings),
                    "verified_after_426": verifiedAfter426 ? "true" : "false"
                ]
            )
            return remoteFilename
        } catch {
            await client.disconnect()
            recordFailure(error, settings: settings, requestID: requestID)
            throw error
        }
    }

    private func makeConfiguration(for settings: FTPSettingsSnapshot) -> FTPClientConfiguration {
        let security: FTPTransportSecurity = settings.useFTPS ? .explicitTLS : .none
        var configuration = FTPClientConfiguration(
            host: settings.host,
            port: settings.port,
            username: settings.username,
            password: settings.password,
            security: security,
            dataConnectionMode: .passive,
            dataProtection: settings.useFTPS ? .privateData : .matchControl,
            connectTimeout: 20,
            readTimeout: 45,
            requireServerCertificateValidation: true,
            minimumTLSVersion: .tls12,
            transferType: .binary,
            preferEPSV: true,
            usePASVAdvertisedAddress: false
        )
        if settings.useFTPS {
            // TLS 1.2 vermeidet den bekannten Abbruch beim Schließen eines
            // TLS-1.3-Datenkanals. Session Resumption wird von vielen FTPS-
            // Servern für den verschlüsselten Datenkanal verlangt.
            configuration.maximumTLSVersion = .tls12
            configuration.enableTLSSessionResumption = true
        }
        return configuration
    }

    private func transportName(for settings: FTPSettingsSnapshot) -> String {
        settings.useFTPS ? "ftps_explicit_tls12_passive_session_resume" : "ftp_plain_passive"
    }

    /// Wechselt in den Zielordner und legt fehlende Ordner selbst an. Der
    /// erste Versuch vermeidet unnötige MKD-Aufrufe bei einem bestehenden
    /// Ordner; nur ein FTP-550-Fehler löst den Aufbaupfad aus.
    private func selectRemoteDirectory(_ directory: String, client: FTPClient) async throws {
        let path = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        do {
            try await client.changeDirectory(path)
            return
        } catch let error as FTPError {
            guard case .serverReply(let code, _) = error, code == 550 else { throw error }
        }

        // Im Aufbaupfad immer absolute Pfade verwenden. Sonst würde nach dem
        // Wechsel in einen relativen ersten Ordner der nächste Bestandteil
        // erneut relativ zu diesem Ordner interpretiert.
        let absolutePath = path.hasPrefix("/") ? path : "/" + path
        let components = absolutePath.split(separator: "/").map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\r") && !$0.contains("\n") }) else {
            throw FTPLogUploadError.invalidRemoteDirectory
        }
        var current = "/"
        for component in components {
            if current.isEmpty {
                current = component
            } else if current == "/" {
                current += component
            } else {
                current += "/" + component
            }
            do {
                try await client.changeDirectory(current)
            } catch {
                try await client.createDirectory(current)
                try await client.changeDirectory(current)
            }
        }
    }

    private func is426(_ error: Error) -> Bool {
        guard let ftpError = error as? FTPError else { return false }
        if case .serverReply(let code, _) = ftpError { return code == 426 }
        return false
    }

    private func remoteFileHasSize(
        configuration: FTPClientConfiguration,
        remoteDirectory: String,
        remotePath: String,
        expectedSize: Int
    ) async -> Bool {
        let verificationClient = FTPClient(configuration: configuration)
        do {
            try await verificationClient.connect()
            try await selectRemoteDirectory(remoteDirectory, client: verificationClient)
            let size = try await verificationClient.fileSize(remotePath)
            await verificationClient.disconnect()
            return size == UInt64(expectedSize)
        } catch {
            await verificationClient.disconnect()
            return false
        }
    }

    private func recordFailure(_ error: Error, settings: FTPSettingsSnapshot, requestID: String?) {
        let secrets = [settings.password, settings.username]
        DiagnosticLogger.shared.record(
            category: .upload,
            event: "upload_failed",
            requestID: requestID,
            fields: [
                "error_code": ftpErrorCode(error) ?? DiagnosticErrorCode.upload(error),
                "error": DiagnosticErrorCode.uploadMessage(error, redacting: secrets),
                "transport": transportName(for: settings)
            ]
        )
    }

    private func ftpErrorCode(_ error: Error) -> String? {
        guard let ftpError = error as? FTPError else { return nil }
        if case .serverReply(let code, _) = ftpError {
            guard let responseCode = code else { return nil }
            return "ftp_\(responseCode)"
        }
        return nil
    }
}
