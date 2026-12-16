import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// SHA-256 для PKCE. У застосунках — CryptoKit, якого немає на Linux.
public protocol SHA256Hashing: Sendable {
    func sha256(_ data: Data) -> Data
}

/// Пара PKCE (RFC 7636, метод S256). `verifier` — секрет до завершення входу.
struct PKCEPair: Equatable {
    let verifier: String
    let challenge: String

    init(verifier: String, hasher: SHA256Hashing) {
        self.verifier = verifier
        challenge = Self.base64URL(hasher.sha256(Data(verifier.utf8)))
    }

    /// 32 випадкові байти → 43 символи. `SystemRandomNumberGenerator` криптографічно стійкий.
    static func random(hasher: SHA256Hashing) -> PKCEPair {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return PKCEPair(verifier: base64URL(Data(bytes)), hasher: hasher)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct DropboxTokens: Equatable {
    var accessToken: String
    var expiresAt: Date
    /// Є лише у відповіді на обмін коду.
    var refreshToken: String?
}

/// Вхід через OAuth PKCE без App secret і без `redirect_uri` (DS2, DS3). Нічого не зберігає.
struct DropboxOAuth: Sendable {
    static let scopes = ["account_info.read", "files.content.read", "files.content.write"]

    let appKey: String
    let transport: HTTPTransport
    let dateProvider: DateProvider
    let logger: RedactingLogger?

    /// App key — лише латинські літери й цифри.
    static func isValidAppKey(_ appKey: String) -> Bool {
        !appKey.isEmpty && appKey.count <= 64
            && appKey.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    func authorizationURL(challenge: String) -> URL? {
        var components = URLComponents(string: "https://www.dropbox.com/oauth2/authorize")
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "token_access_type", value: "offline"),
            URLQueryItem(name: "scope", value: Self.scopes.joined(separator: " ")),
        ]
        return components?.url
    }

    func exchange(code: String, verifier: String) async throws -> DropboxTokens {
        let tokens = try await requestTokens(
            [
                ("grant_type", "authorization_code"),
                ("code", code),
                ("code_verifier", verifier),
                ("client_id", appKey),
            ],
            invalidGrant: .invalidLoginCode
        )
        guard tokens.refreshToken != nil else { throw SyncError.transport("no refresh token") }
        return tokens
    }

    func refresh(refreshToken: String) async throws -> DropboxTokens {
        try await requestTokens(
            [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", appKey)],
            invalidGrant: .signInRequired
        )
    }

    // MARK: - Private

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: TimeInterval
        let refresh_token: String?
        let scope: String?
    }

    private struct ErrorResponse: Decodable {
        let error: String
    }

    private func requestTokens(_ fields: [(String, String)], invalidGrant: SyncError) async throws -> DropboxTokens {
        var request = URLRequest(url: DropboxEndpoint.token.url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.formEncoded(fields).utf8)
        let (data, response) = try await DropboxHTTP.send(request, name: "token", transport: transport, logger: logger)

        guard (200..<300).contains(response.statusCode) else {
            // Тіло помилки сюди не потрапляє далі за код `error`: воно могло б повторити надіслані секрети.
            let code = (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.error ?? ""
            if code.hasPrefix("invalid_grant") { throw invalidGrant }
            if code.hasPrefix("invalid_client") || code.hasPrefix("unauthorized_client") {
                throw SyncError.invalidAppKey
            }
            throw DropboxHTTP.commonError(response) ?? .rejected(status: response.statusCode, message: "")
        }
        guard let tokens = try? JSONDecoder().decode(TokenResponse.self, from: data) else {
            throw SyncError.transport("invalid token response")
        }
        if let granted = tokens.scope?.split(separator: " ").map(String.init),
           let missing = Self.scopes.first(where: { !granted.contains($0) }) {
            throw SyncError.missingScope(missing)
        }
        return DropboxTokens(
            accessToken: tokens.access_token,
            expiresAt: dateProvider.now().addingTimeInterval(tokens.expires_in),
            refreshToken: tokens.refresh_token
        )
    }

    static func formEncoded(_ fields: [(String, String)]) -> String {
        var allowed = CharacterSet(charactersIn: "a"..."z")
        allowed.insert(charactersIn: "A"..."Z")
        allowed.insert(charactersIn: "0"..."9")
        allowed.insert(charactersIn: "-._~")
        return fields
            .map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
    }
}

/// Access token у пам'яті; оновлюється за потреби, одночасно — один запит (DS4).
actor DropboxTokenProvider {
    private let oauth: DropboxOAuth
    private let refreshToken: String
    private let registerSecret: @Sendable (String) -> Void
    private let dateProvider: DateProvider
    private var current: DropboxTokens?
    private var refreshing: Task<DropboxTokens, Error>?

    init(
        oauth: DropboxOAuth,
        refreshToken: String,
        initial: DropboxTokens? = nil,
        registerSecret: @escaping @Sendable (String) -> Void
    ) {
        self.oauth = oauth
        self.refreshToken = refreshToken
        self.registerSecret = registerSecret
        dateProvider = oauth.dateProvider
        current = initial
        registerSecret(refreshToken)
        if let initial { registerSecret(initial.accessToken) }
    }

    /// - Parameter rejected: токен, на який сервер відповів 401; він більше не використовується.
    func accessToken(rejecting rejected: String? = nil) async throws -> String {
        if let current, current.accessToken != rejected,
           current.expiresAt > dateProvider.now().addingTimeInterval(60) {
            return current.accessToken
        }
        if let refreshing { return try await refreshing.value.accessToken }
        let task = Task { [oauth, refreshToken] in try await oauth.refresh(refreshToken: refreshToken) }
        refreshing = task
        defer { refreshing = nil }
        let tokens = try await task.value
        registerSecret(tokens.accessToken)
        current = tokens
        return tokens.accessToken
    }
}
