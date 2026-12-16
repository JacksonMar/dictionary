import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct DropboxAccount: Equatable {
    let id: String
    let name: String
}

/// Dropbox API v2: акаунт, відкликання токена, завантаження і запис файлу.
struct DropboxClient: Sendable {
    let tokens: DropboxTokenProvider
    let transport: HTTPTransport
    let logger: RedactingLogger?

    func account() async throws -> DropboxAccount {
        struct Response: Decodable {
            struct Name: Decodable { let display_name: String }
            let account_id: String
            let name: Name
        }
        let (data, response) = try await send(.account, name: "account", body: Data("null".utf8))
        guard response.statusCode == 200 else { throw error(data, response) }
        guard let account = try? JSONDecoder().decode(Response.self, from: data) else {
            throw SyncError.transport("invalid account response")
        }
        return DropboxAccount(id: account.account_id, name: account.name.display_name)
    }

    /// Відкликає і refresh token, і всі його access tokens.
    func revoke() async throws {
        let (data, response) = try await send(.revoke, name: "revoke", body: Data("null".utf8), timeout: 10)
        guard response.statusCode == 200 else { throw error(data, response) }
    }

    func download(path: String) async throws -> RemoteDictionaryFile? {
        struct Metadata: Decodable { let rev: String }
        let (data, response) = try await send(.download, name: "download", argument: ["path": path])
        if response.statusCode == 409, errorSummary(data).hasPrefix("path/not_found") { return nil }
        guard response.statusCode == 200 else { throw error(data, response) }
        guard let header = response.value(forHTTPHeaderField: "Dropbox-API-Result"),
              let metadata = try? JSONDecoder().decode(Metadata.self, from: Data(header.utf8)) else {
            throw SyncError.transport("invalid download response")
        }
        return RemoteDictionaryFile(data: data, revision: metadata.rev)
    }

    /// Ніколи не використовує `overwrite` (DS9).
    func upload(_ body: Data, path: String, replacing revision: String?) async throws {
        let mode: Any = revision.map { [".tag": "update", "update": $0] } ?? "add"
        let (data, response) = try await send(
            .upload,
            name: "upload",
            argument: ["path": path, "mode": mode, "autorename": false, "strict_conflict": true, "mute": true],
            body: body
        )
        guard response.statusCode != 200 else { return }
        if response.statusCode == 409 {
            let summary = errorSummary(data)
            // Файл змінено або видалено після download.
            if summary.hasPrefix("path/conflict") || summary.hasPrefix("path/not_found") { throw SyncError.conflict }
            if summary.contains("insufficient_space") { throw SyncError.insufficientSpace }
        }
        throw error(data, response)
    }

    // MARK: - Private

    /// 401 → новий access token і одна повторна спроба.
    private func send(
        _ endpoint: DropboxEndpoint,
        name: String,
        argument: [String: Any]? = nil,
        body: Data? = nil,
        timeout: TimeInterval = 60
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: endpoint.url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        if let argument {
            // Значення — лише ASCII (назва словника перевірена), тож заголовок не потребує екранування.
            let json = try JSONSerialization.data(withJSONObject: argument, options: [.sortedKeys, .withoutEscapingSlashes])
            request.setValue(String(decoding: json, as: UTF8.self), forHTTPHeaderField: "Dropbox-API-Arg")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let token = try await tokens.accessToken()
        let first = try await attempt(request, name: name, token: token)
        guard first.1.statusCode == 401 else { return first }
        if errorSummary(first.0).hasPrefix("missing_scope") { throw error(first.0, first.1) }
        let renewed = try await tokens.accessToken(rejecting: token)
        return try await attempt(request, name: name, token: renewed)
    }

    private func attempt(_ request: URLRequest, name: String, token: String) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await DropboxHTTP.send(request, name: name, transport: transport, logger: logger)
    }

    private struct ErrorBody: Decodable {
        struct Details: Decodable { let required_scope: String? }
        let error_summary: String?
        let error: Details?
    }

    private func errorSummary(_ data: Data) -> String {
        (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error_summary ?? ""
    }

    private func error(_ data: Data, _ response: HTTPURLResponse) -> SyncError {
        if let common = DropboxHTTP.commonError(response) { return common }
        let summary = errorSummary(data)
        switch response.statusCode {
        case 401 where summary.hasPrefix("missing_scope"):
            let scope = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error?.required_scope
            return .missingScope(scope ?? "")
        case 401:
            return .signInRequired
        case 400:
            // Дозвіл не ввімкнено в самому Dropbox-застосунку: відповідь — звичайний текст.
            if let scope = Self.requiredScope(in: String(decoding: data, as: UTF8.self)) {
                return .missingScope(scope)
            }
        case 409 where summary.contains("too_many_write_operations"):
            return .rateLimited(retryAfter: nil)
        default:
            break
        }
        let message = logger?.redact(summary) ?? summary
        return .rejected(status: response.statusCode, message: String(message.prefix(200)))
    }

    private static func requiredScope(in text: String) -> String? {
        guard let match = text.range(of: "required scope '[a-z_.]+'", options: .regularExpression) else { return nil }
        return String(text[match].dropFirst("required scope '".count).dropLast())
    }
}

/// `/<назва>.json` в App folder.
struct DropboxDictionaryStore: RemoteDictionaryStore {
    let client: DropboxClient
    let dictionaryName: String

    /// Дозволені символи: `A–Z a–z 0–9 - _` (DS6).
    static func isValidName(_ name: String) -> Bool {
        (1...64).contains(name.count) && name.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_")
        }
    }

    private var path: String { "/\(dictionaryName).json" }

    func download() async throws -> RemoteDictionaryFile? {
        try await client.download(path: path)
    }

    func upload(_ data: Data, replacing revision: String?) async throws {
        try await client.upload(data, path: path, replacing: revision)
    }
}
