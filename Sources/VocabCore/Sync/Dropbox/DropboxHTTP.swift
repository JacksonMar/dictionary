import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum DropboxEndpoint: String {
    case token = "https://api.dropboxapi.com/oauth2/token"
    case revoke = "https://api.dropboxapi.com/2/auth/token/revoke"
    case account = "https://api.dropboxapi.com/2/users/get_current_account"
    case download = "https://content.dropboxapi.com/2/files/download"
    case upload = "https://content.dropboxapi.com/2/files/upload"

    var url: URL {
        guard let url = URL(string: rawValue) else { preconditionFailure("invalid endpoint") }
        return url
    }
}

/// Спільне для всіх запитів: журнал без заголовків і тіла, помилки транспорту й статусів.
enum DropboxHTTP {
    static func send(
        _ request: URLRequest,
        name: String,
        transport: HTTPTransport,
        logger: RedactingLogger?
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await transport.send(request)
            logger?.info("Dropbox \(name): status=\(response.statusCode)")
            return (data, response)
        } catch {
            let mapped = SyncError.from(error)
            logger?.error("Dropbox \(name) failed: \(mapped.logName)")
            throw mapped
        }
    }

    /// Помилки, однакові для всіх запитів.
    static func commonError(_ response: HTTPURLResponse) -> SyncError? {
        switch response.statusCode {
        case 429:
            return .rateLimited(retryAfter: ClaudeError.parseRetryAfter(
                response.value(forHTTPHeaderField: "Retry-After")
            ))
        case 500...599:
            return .server(status: response.statusCode)
        default:
            return nil
        }
    }
}
