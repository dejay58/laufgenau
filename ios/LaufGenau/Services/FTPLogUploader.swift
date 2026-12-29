import Foundation
import FTPClient

enum FTPLogUploadError: LocalizedError {
    case notConfigured

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Bitte zuerst Host, Benutzername und Passwort in den FTP-Einstellungen eintragen."
        }
    }
}

/// Upload der lokalen JSONL-Diagnose über explizites FTPS (Standard) oder,
/// nach ausdrücklicher Auswahl in der UI, unverschlüsseltes FTP. Es gibt keinen
/// automatischen Fallback von FTPS auf Klartext.
struct FTPLogUploader {
    func upload(settings: FTPSettingsSnapshot, requestID: String? = nil) async throws -> String {
        guard settings.host.isEmpty == false,
              settings.username.isEmpty == false,
              settings.password.isEmpty == false,
              (1...65_535).contains(settings.port) else {
            throw FTPLogUploadError.notConfigured
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let remoteFilename = "runningmaps-diagnostics-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).jsonl"
        let options = FTPExportOptions(
            username: settings.username,
            password: settings.password,
            host: settings.host,
            port: settings.port,
            authentication: settings.useFTPS ? .explicitTLS : .plain,
            remoteDirectory: settings.remoteDirectory,
            passive: true,
            requireServerCertificateValidation: true,
            connectTimeout: 20,
            readTimeout: 45
        )

        do {
            let result = try await FTPExport.upload(
                file: DiagnosticLogger.shared.logURL(),
                remoteFilename: remoteFilename,
                options: options
            )
            DiagnosticLogger.shared.record(
                category: .upload,
                event: "upload_succeeded",
                requestID: requestID,
                fields: [
                    "remote_file": result.remotePath,
                    "bytes": String(result.sentBytes),
                    "transport": settings.useFTPS ? "ftps_explicit" : "ftp_plain"
                ]
            )
            return result.remotePath
        } catch {
            let secrets = [settings.password, settings.username]
            DiagnosticLogger.shared.record(
                category: .upload,
                event: "upload_failed",
                requestID: requestID,
                fields: [
                    "error_code": DiagnosticErrorCode.upload(error),
                    "error": DiagnosticErrorCode.uploadMessage(error, redacting: secrets),
                    "transport": settings.useFTPS ? "ftps_explicit" : "ftp_plain"
                ]
            )
            throw error
        }
    }
}
