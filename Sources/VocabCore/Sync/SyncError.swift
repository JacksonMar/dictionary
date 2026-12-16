import Foundation

/// Помилки синхронізації (SYNC_PLAN §3.2). Жодна не містить токенів, коду входу чи слів користувача.
public enum SyncError: Error, Equatable, Sendable {
    case notConnected
    case offline
    case timeout
    case server(status: Int)
    case rateLimited(retryAfter: TimeInterval?)
    /// Доступ відкликано або токена немає.
    case signInRequired
    case missingScope(String)
    case insufficientSpace
    /// Файл змінив інший пристрій. Після `SyncService.maxConflictAttempts` спроб доходить до UI.
    case conflict
    /// Файл у Dropbox не є словником або містить некоректні дані. Нічого не змінено (§3, крок 2).
    case remoteInvalid
    case remoteNewerSchema(Int)
    /// Локальний словник не завантажено або не вдалося зберегти.
    case localStorage(String)
    case secretStorage(String)
    case invalidAppKey
    case invalidDictionaryName
    case invalidLoginCode
    /// Вхід не розпочато (або застосунок перезапустили): потрібно натиснути «Підключити» знову.
    case loginNotStarted
    /// Попередня дія входу ще триває.
    case busy
    case rejected(status: Int, message: String)
    case transport(String)
}

extension SyncError {
    /// Текст для UI поточною мовою інтерфейсу (`L10n.current`).
    public var userMessage: String {
        userMessage(in: L10n.current)
    }

    public func userMessage(in language: AppLanguage) -> String {
        func text(_ key: L10nKey, _ args: [String: String] = [:]) -> String {
            L10n.text(key, args, language: language)
        }
        switch self {
        case .notConnected: return text(.syncErrorNotConnected)
        case .offline: return text(.syncErrorOffline)
        case .timeout: return text(.syncErrorTimeout)
        case .server(let status): return text(.syncErrorServer, ["status": String(status)])
        case .rateLimited: return text(.syncErrorRateLimited)
        case .signInRequired: return text(.syncErrorSignInRequired)
        case .missingScope(let scope): return text(.syncErrorMissingScope, ["scope": scope])
        case .insufficientSpace: return text(.syncErrorInsufficientSpace)
        case .conflict: return text(.syncErrorConflict)
        case .remoteInvalid: return text(.syncErrorRemoteInvalid)
        case .remoteNewerSchema: return text(.syncErrorRemoteNewerSchema)
        case .localStorage(let reason), .secretStorage(let reason): return reason
        case .invalidAppKey: return text(.syncErrorInvalidAppKey)
        case .invalidDictionaryName: return text(.syncErrorInvalidDictionaryName)
        case .invalidLoginCode: return text(.syncErrorInvalidLoginCode)
        case .loginNotStarted: return text(.syncErrorLoginNotStarted)
        case .busy: return text(.syncErrorBusy)
        case .rejected(let status, let message):
            return message.isEmpty
                ? text(.syncErrorServer, ["status": String(status)])
                : text(.syncErrorRejected, ["status": String(status), "message": message])
        case .transport(let reason): return text(.syncErrorTransport, ["reason": reason])
        }
    }

    /// Коротка назва для логу (без деталей).
    public var logName: String {
        switch self {
        case .server(let status): return "server(\(status))"
        case .rejected(let status, _): return "rejected(\(status))"
        case .missingScope(let scope): return "missingScope(\(scope))"
        case .remoteNewerSchema(let version): return "remoteNewerSchema(\(version))"
        case .rateLimited: return "rateLimited"
        case .localStorage: return "localStorage"
        case .secretStorage: return "secretStorage"
        case .transport: return "transport"
        default: return String(describing: self)
        }
    }

    /// Будь-яка помилка → `SyncError`.
    static func from(_ error: Error) -> SyncError {
        switch error {
        case let error as SyncError: return error
        case let error as RepositoryError: return .localStorage(error.userMessage)
        case let error as StorageError: return .localStorage(error.userMessage)
        case let error as SecretStoreError: return .secretStorage(error.userMessage)
        default: break
        }
        // Той самий поділ кодів `URLError`, що й для Claude.
        switch ClaudeError.from(transportError: error) {
        case .offline: return .offline
        case .timeout: return .timeout
        case .transport(let reason): return .transport(reason)
        default: return .transport("unknown")
        }
    }
}
