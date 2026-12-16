import Foundation
import XCTest
@testable import VocabCore

/// I8b.1 — вхід PKCE, обмін коду, оновлення токена, розбір помилок Dropbox.
final class DropboxOAuthTests: XCTestCase {
    private let dropbox = FakeDropbox()
    private let clock = FixedDateProvider(TestDates.reference)
    private var oauth: DropboxOAuth {
        DropboxOAuth(
            appKey: FakeDropbox.appKey, transport: URLSessionTransport(session: MockURLProtocol.makeSession()),
            dateProvider: clock, logger: nil
        )
    }

    override func setUp() {
        super.setUp()
        dropbox.install()
    }

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient(tokens: DropboxTokens? = nil) -> DropboxClient {
        let oauth = self.oauth
        return DropboxClient(
            tokens: DropboxTokenProvider(
                oauth: oauth, refreshToken: FakeDropbox.refreshToken, initial: tokens, registerSecret: { _ in }
            ),
            transport: oauth.transport, logger: nil
        )
    }

    private func assertThrows<T>(
        _ expected: SyncError, line: UInt = #line, _ body: () async throws -> T
    ) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? SyncError, expected, line: line)
        }
    }

    // MARK: PKCE

    func testHasherAgainstStandardVector() {
        let hex = TestSHA256().sha256(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testPKCEMatchesRFC7636AppendixB() {
        let pair = PKCEPair(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", hasher: TestSHA256())
        XCTAssertEqual(pair.challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testRandomVerifierIsValidAndUnique() {
        let verifiers = (0..<50).map { _ in PKCEPair.random(hasher: TestSHA256()).verifier }
        XCTAssertEqual(Set(verifiers).count, 50)
        for verifier in verifiers {
            XCTAssertEqual(verifier.count, 43)
            XCTAssertNotNil(verifier.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression))
        }
    }

    func testAuthorizationURL() throws {
        let url = try XCTUnwrap(oauth.authorizationURL(challenge: "CHALLENGE"))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "www.dropbox.com")
        XCTAssertEqual(components.path, "/oauth2/authorize")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query, [
            "client_id": FakeDropbox.appKey, "response_type": "code", "code_challenge": "CHALLENGE",
            "code_challenge_method": "S256", "token_access_type": "offline",
            "scope": "account_info.read files.content.read files.content.write",
        ])
    }

    // MARK: Токени

    func testExchangeSendsVerifierInBodyWithoutSecretOrRedirect() async throws {
        let tokens = try await oauth.exchange(code: FakeDropbox.code, verifier: "VERI+FIER")
        XCTAssertEqual(tokens.refreshToken, FakeDropbox.refreshToken)
        XCTAssertEqual(tokens.expiresAt, clock.now().addingTimeInterval(14400))
        let request = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertNil(request.request.url?.query)
        let body = String(decoding: request.body, as: UTF8.self)
        XCTAssertTrue(body.contains("code_verifier=VERI%2BFIER"), body)
        XCTAssertTrue(body.contains("client_id=\(FakeDropbox.appKey)"))
        XCTAssertFalse(body.contains("client_secret"))
        XCTAssertFalse(body.contains("redirect_uri"))
    }

    func testTokenErrors() async {
        await assertThrows(.invalidLoginCode) { try await self.oauth.exchange(code: "WRONG", verifier: "v") }
        dropbox.enqueue("token", FakeDropbox.json(400, ["error": "invalid_client: Invalid client_id"]))
        await assertThrows(.invalidAppKey) { try await self.oauth.exchange(code: FakeDropbox.code, verifier: "v") }
        dropbox.revokeAccess()
        await assertThrows(.signInRequired) { try await self.oauth.refresh(refreshToken: FakeDropbox.refreshToken) }
        dropbox.enqueue("token", ClaudeFixtures.urlError(.notConnectedToInternet))
        await assertThrows(.offline) { try await self.oauth.refresh(refreshToken: FakeDropbox.refreshToken) }
    }

    func testMissingScopeIsReportedAtLogin() async {
        dropbox.grantedScope = "account_info.read files.content.read"
        await assertThrows(.missingScope("files.content.write")) {
            try await self.oauth.exchange(code: FakeDropbox.code, verifier: "v")
        }
    }

    func testAccessTokenIsReusedThenRefreshedBeforeExpiry() async throws {
        let client = makeClient()
        _ = try await client.account()
        _ = try await client.account()
        XCTAssertEqual(dropbox.count("token"), 1)
        clock.advance(by: 14400 - 30)
        _ = try await client.account()
        XCTAssertEqual(dropbox.count("token"), 2)
    }

    func testRejectedTokenIsRefreshedOnce() async throws {
        let client = makeClient()
        _ = try await client.account()
        dropbox.expireAccessTokens()
        _ = try await client.account()
        XCTAssertEqual(dropbox.count("token"), 2)

        let expired = FakeDropbox.json(401, ["error_summary": "expired_access_token/"])
        dropbox.enqueue("get_current_account", expired, expired)
        let before = dropbox.count("get_current_account")
        await assertThrows(.signInRequired) { try await client.account() }
        XCTAssertEqual(dropbox.count("get_current_account") - before, 2)
    }

    func testParallelRequestsShareOneRefresh() async throws {
        let client = makeClient()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await client.account() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(dropbox.count("token"), 1)
    }

    // MARK: Файли

    func testUploadArguments() async throws {
        let client = makeClient()
        try await client.upload(Data("{}".utf8), path: "/dictionary.json", replacing: nil)
        let file = try await client.download(path: "/dictionary.json")
        let revision = try XCTUnwrap(file).revision
        try await client.upload(Data("{}".utf8), path: "/dictionary.json", replacing: revision)

        let arguments = try MockURLProtocol.requests
            .filter { $0.request.url?.lastPathComponent == "upload" }
            .map { recorded -> [String: Any] in
                let header = try XCTUnwrap(recorded.request.value(forHTTPHeaderField: "Dropbox-API-Arg"))
                XCTAssertEqual(recorded.request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
                return try jsonObject(Data(header.utf8))
            }
        XCTAssertEqual(arguments.count, 2)
        XCTAssertEqual(arguments[0]["mode"] as? String, "add")
        XCTAssertEqual(arguments[1]["mode"] as? [String: String], [".tag": "update", "update": revision])
        for argument in arguments {
            XCTAssertEqual(argument["autorename"] as? Bool, false)
            XCTAssertEqual(argument["strict_conflict"] as? Bool, true)
            XCTAssertEqual(argument["path"] as? String, "/dictionary.json")
        }
    }

    func testFileErrors() async throws {
        let client = makeClient()
        func upload(_ reply: MockURLProtocol.Reply, _ expected: SyncError, line: UInt = #line) async {
            dropbox.enqueue("upload", reply)
            await assertThrows(expected, line: line) {
                try await client.upload(Data(), path: "/dictionary.json", replacing: "r")
            }
        }
        let json = FakeDropbox.json
        await upload(json(409, ["error_summary": "path/insufficient_space/..", "error": [".tag": "path"]], [:]),
                     .insufficientSpace)
        await upload(json(409, ["error_summary": "path/conflict/file/"], [:]), .conflict)
        await upload(json(409, ["error_summary": "path/too_many_write_operations/"], [:]), .rateLimited(retryAfter: nil))
        await upload(json(429, [:], ["Retry-After": "17"]), .rateLimited(retryAfter: 17))
        await upload(json(503, [:], [:]), .server(status: 503))
        await upload(json(401, ["error_summary": "missing_scope/.",
                                "error": [".tag": "missing_scope", "required_scope": "files.content.write"]], [:]),
                     .missingScope("files.content.write"))
        let text = "Your app is not permitted: it does not have the required scope 'files.content.write'. Enable it."
        await upload(.response(status: 400, headers: [:], body: Data(text.utf8)), .missingScope("files.content.write"))
        await upload(json(409, ["error_summary": "path/disallowed_name/"], [:]),
                     .rejected(status: 409, message: "path/disallowed_name/"))
        await upload(ClaudeFixtures.urlError(.timedOut), .timeout)

        let missing = try await client.download(path: "/nothing.json")
        XCTAssertNil(missing)
        dropbox.enqueue("download", json(409, ["error_summary": "path/not_file/"], [:]))
        await assertThrows(.rejected(status: 409, message: "path/not_file/")) {
            try await client.download(path: "/dictionary.json")
        }
        dropbox.enqueue("download", json(200, [:], [:]))
        await assertThrows(.transport("invalid download response")) {
            try await client.download(path: "/dictionary.json")
        }
    }

    func testNameAndAppKeyValidation() {
        for name in ["dictionary", "My-Dict_2", "a"] { XCTAssertTrue(DropboxDictionaryStore.isValidName(name), name) }
        for name in ["", "a/b", "../x", "a b", "словник", "a.json", "é", String(repeating: "a", count: 65)] {
            XCTAssertFalse(DropboxDictionaryStore.isValidName(name), name)
        }
        XCTAssertTrue(DropboxOAuth.isValidAppKey(FakeDropbox.appKey))
        for key in ["", "a b", "ключ", "a&b=c"] { XCTAssertFalse(DropboxOAuth.isValidAppKey(key), key) }
    }
}
