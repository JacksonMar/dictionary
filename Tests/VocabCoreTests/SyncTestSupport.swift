import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VocabCore

/// SHA-256 для тестів (FIPS 180-4): CryptoKit на Linux немає, у застосунках — він.
struct TestSHA256: SHA256Hashing {
    private static let k: [UInt32] = {
        func isPrime(_ n: Int) -> Bool { !(2..<n).contains { $0 * $0 <= n && n % $0 == 0 } }
        return (2...311).filter(isPrime).map { fraction(cbrt(Double($0))) }
    }()
    private static func fraction(_ value: Double) -> UInt32 {
        UInt32((value - value.rounded(.down)) * 4_294_967_296)
    }

    func sha256(_ data: Data) -> Data {
        var hash = [2, 3, 5, 7, 11, 13, 17, 19].map { Self.fraction(Double($0).squareRoot()) }
        var message = [UInt8](data) + [0x80]
        while message.count % 64 != 56 { message.append(0) }
        let bitCount = UInt64(data.count) * 8
        message += (0..<8).reversed().map { UInt8(truncatingIfNeeded: bitCount >> (UInt64($0) * 8)) }
        func rotate(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for start in stride(from: 0, to: message.count, by: 64) {
            var w = (0..<16).map { i in
                (0..<4).reduce(UInt32(0)) { ($0 << 8) | UInt32(message[start + i * 4 + $1]) }
            }
            for i in 16..<64 {
                let s0 = rotate(w[i - 15], 7) ^ rotate(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotate(w[i - 2], 17) ^ rotate(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w.append(w[i - 16] &+ s0 &+ w[i - 7] &+ s1)
            }
            var v = hash
            for i in 0..<64 {
                let s1 = rotate(v[4], 6) ^ rotate(v[4], 11) ^ rotate(v[4], 25)
                let choice = (v[4] & v[5]) ^ (~v[4] & v[6])
                let t1 = v[7] &+ s1 &+ choice &+ Self.k[i] &+ w[i]
                let s0 = rotate(v[0], 2) ^ rotate(v[0], 13) ^ rotate(v[0], 22)
                let majority = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
                v = [t1 &+ s0 &+ majority, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
            }
            for i in 0..<8 { hash[i] = hash[i] &+ v[i] }
        }
        return Data(hash.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * UInt32($0))) } })
    }
}

/// Dropbox у пам'яті за `MockURLProtocol`: токени, акаунт, файл з `rev`, умовний запис.
final class FakeDropbox: @unchecked Sendable {
    static let appKey = "testappkey12345"
    static let code = "LOGIN-CODE-abcdef123456"
    static let refreshToken = "REFRESH-TOKEN-abcdef123456"

    private let lock = NSRecursiveLock()
    private var files: [String: (data: Data, revision: Int)] = [:]
    private var revisionCounter = 0
    private var tokenCounter = 0
    /// Access token → refresh token, з якого його отримано.
    private var validTokens: [String: String] = [:]
    private var issued: [String] = []
    private var revokedTokens: Set<String> = []
    private var overrides: [String: [MockURLProtocol.Reply]] = [:]
    private var calls: [String] = []

    var accountID = "dbid:owner"
    var grantedScope: String? = "account_info.read files.content.read files.content.write"
    /// Викликається перед обробкою upload — «інший пристрій встиг раніше».
    var beforeUpload: (() -> Void)?

    func install() {
        MockURLProtocol.reset()
        MockURLProtocol.setHandler { [self] in handle($0) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    // MARK: Керування з тесту

    /// Наступні відповіді для кінцевої точки (`download`, `upload`, `token`, `revoke`, `get_current_account`).
    func enqueue(_ endpoint: String, _ replies: MockURLProtocol.Reply...) {
        locked { overrides[endpoint, default: []] += replies }
    }

    func expireAccessTokens() { locked { validTokens.removeAll() } }
    func revokeAccess() { locked { validTokens.removeAll(); revokedTokens.formUnion(issued + [Self.refreshToken]) } }
    /// Жоден з виданих токенів більше не діє.
    var isRevoked: Bool { locked { !issued.isEmpty && revokedTokens.isSuperset(of: issued) } }
    func isRevoked(_ refreshToken: String) -> Bool { locked { revokedTokens.contains(refreshToken) } }

    func count(_ endpoint: String) -> Int { locked { calls.filter { $0 == endpoint }.count } }

    func setFile(_ data: Data, path: String = "/dictionary.json") {
        locked {
            revisionCounter += 1
            files[path] = (data, revisionCounter)
        }
    }

    func setFile(_ state: SyncState, path: String = "/dictionary.json") throws {
        setFile(try SyncFile.encode(state, now: TestDates.reference), path: path)
    }

    func removeFile(path: String = "/dictionary.json") { locked { files[path] = nil } }

    func file(_ path: String = "/dictionary.json") -> Data? { locked { files[path]?.data } }

    func words(_ path: String = "/dictionary.json") throws -> [String] {
        guard let data = file(path) else { return [] }
        return try SyncFile.parse(data).entries.map(\.word).sorted()
    }

    // MARK: Сервер

    static func json(_ status: Int, _ object: [String: Any], headers: [String: String] = [:]) -> MockURLProtocol.Reply {
        // swiftlint:disable:next force_try
        .response(status: status, headers: headers, body: try! JSONSerialization.data(withJSONObject: object))
    }

    private func handle(_ recorded: MockURLProtocol.RecordedRequest) -> MockURLProtocol.Reply {
        let endpoint = recorded.request.url?.lastPathComponent ?? ""
        if endpoint == "upload" {
            let hook: (() -> Void)? = locked { let hook = beforeUpload; beforeUpload = nil; return hook }
            hook?()
        }
        lock.lock(); defer { lock.unlock() }
        calls.append(endpoint)
        if var queue = overrides[endpoint], !queue.isEmpty {
            let reply = queue.removeFirst()
            overrides[endpoint] = queue
            return reply
        }
        if endpoint == "token" { return token(String(decoding: recorded.body, as: UTF8.self)) }

        let bearer = recorded.request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count) ?? ""
        guard let owner = validTokens[String(bearer)] else {
            return Self.json(401, ["error_summary": "expired_access_token/...", "error": [".tag": "expired_access_token"]])
        }
        let argument = recorded.request.value(forHTTPHeaderField: "Dropbox-API-Arg")
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        let path = argument["path"] as? String ?? ""
        switch endpoint {
        case "get_current_account":
            return Self.json(200, ["account_id": accountID, "name": ["display_name": "Test User"]])
        case "revoke":
            revokedTokens.insert(owner)
            validTokens = validTokens.filter { $0.value != owner }
            return .response(status: 200, headers: [:], body: Data("null".utf8))
        case "download":
            guard let file = files[path] else {
                return Self.json(409, ["error_summary": "path/not_found/..", "error": [".tag": "path"]])
            }
            return .response(
                status: 200,
                headers: ["Dropbox-API-Result": "{\"rev\": \"rev\(file.revision)\", \"size\": \(file.data.count)}"],
                body: file.data
            )
        case "upload":
            let expected = (argument["mode"] as? [String: Any])?["update"] as? String
            let isAdd = argument["mode"] as? String == "add"
            guard isAdd || expected != nil else { return Self.json(400, ["error_summary": "bad mode"]) }
            if expected != nil, files[path] == nil {
                return Self.json(409, ["error_summary": "path/not_found/..", "error": [".tag": "path"]])
            }
            guard files[path].map({ "rev\($0.revision)" }) == expected else {
                return Self.json(409, ["error_summary": "path/conflict/file/...", "error": [".tag": "path"]])
            }
            revisionCounter += 1
            files[path] = (recorded.body, revisionCounter)
            return Self.json(200, ["rev": "rev\(revisionCounter)"])
        default:
            return Self.json(404, [:])
        }
    }

    private func token(_ body: String) -> MockURLProtocol.Reply {
        let isRefresh = body.contains("grant_type=refresh_token")
        let fields = Dictionary(body.split(separator: "&").map { field -> (String, String) in
            let parts = field.split(separator: "=", maxSplits: 1).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }, uniquingKeysWith: { $1 })
        let used = fields["refresh_token"] ?? ""
        let isKnown = used == Self.refreshToken || issued.contains(used)
        guard isRefresh ? isKnown && !revokedTokens.contains(used) : fields["code"] == Self.code else {
            return Self.json(400, ["error": "invalid_grant", "error_description": "bad \(body)"])
        }
        // Кожен вхід дає новий refresh token; перший — `refreshToken`.
        let refresh = isRefresh ? used : issued.isEmpty && revokedTokens.isEmpty
            ? Self.refreshToken : "\(Self.refreshToken)-\(issued.count + 1)"
        if !isRefresh { issued.append(refresh) }
        tokenCounter += 1
        let access = "ACCESS-TOKEN-\(tokenCounter)-abcdef"
        validTokens[access] = refresh
        var reply: [String: Any] = ["access_token": access, "expires_in": 14400, "token_type": "bearer"]
        if let grantedScope { reply["scope"] = grantedScope }
        if !isRefresh { reply["refresh_token"] = refresh }
        return Self.json(200, reply)
    }
}

/// Один пристрій: справжні сховище, репозиторій, `SyncService` і `DropboxAccountManager`.
final class SyncDevice {
    let fixture: StoreFixture
    let repository: DictionaryRepository
    let settings: InMemorySettingsStore
    let secrets: SecretStore
    let logs = CapturingLogSink()
    private let known = KnownSecrets()
    let logger: RedactingLogger
    private(set) var service: SyncService
    private(set) var manager: DropboxAccountManager

    final class KnownSecrets: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Set<String> = []
        func add(_ value: String) { lock.lock(); stored.insert(value); lock.unlock() }
        var values: [String] { lock.lock(); defer { lock.unlock() }; return Array(stored) }
    }

    var registeredSecrets: [String] { known.values }
    var clock: FixedDateProvider { fixture.dateProvider }

    init(secrets: SecretStore = InMemorySecretStore()) async throws {
        fixture = try StoreFixture()
        self.secrets = secrets
        settings = InMemorySettingsStore()
        settings.dropboxAppKey = FakeDropbox.appKey
        repository = DictionaryRepository(store: fixture.store, dateProvider: fixture.dateProvider)
        let known = self.known
        logger = RedactingLogger(sink: logs, secretsProvider: { known.values })
        (service, manager) = Self.make(
            fixture: fixture, repository: repository, settings: settings, secrets: secrets, logger: logger, known: known
        )
        _ = try await repository.load()
    }

    /// Нові `SyncService` і менеджер з тими самими налаштуваннями й Keychain.
    func relaunch() async {
        (service, manager) = Self.make(
            fixture: fixture, repository: repository, settings: settings, secrets: secrets, logger: logger, known: known
        )
        await manager.restore()
    }

    private static func make(
        fixture: StoreFixture, repository: DictionaryRepository, settings: SettingsStore, secrets: SecretStore,
        logger: RedactingLogger, known: KnownSecrets
    ) -> (SyncService, DropboxAccountManager) {
        let service = SyncService(
            repository: repository, settings: settings, dateProvider: fixture.dateProvider, logger: logger
        )
        let backups = BackupManager(
            directory: fixture.directory.paths.backupsDirectory,
            fileSystem: fixture.fileSystem, dateProvider: fixture.dateProvider
        )
        let fileURL = fixture.fileURL
        let manager = DropboxAccountManager(
            sync: service, settings: settings, secrets: secrets,
            transport: URLSessionTransport(session: MockURLProtocol.makeSession()),
            hasher: TestSHA256(), dateProvider: fixture.dateProvider, logger: logger,
            registerSecret: { known.add($0) },
            backup: { try backups.backupBeforeReplacing(fileURL) }
        )
        return (service, manager)
    }

    @discardableResult
    func login() async throws -> FirstSyncResult {
        _ = try await manager.beginLogin()
        return try await manager.finishLogin(code: FakeDropbox.code)
    }

    @discardableResult
    func add(_ word: String, status: EntryStatus = .ready) async throws -> Entry {
        clock.advance(by: 1)
        var draft = TestFixtures.draft(word: word)
        draft.status = status
        if status != .ready { draft.translations = [] }
        return try await repository.add(draft)
    }

    func delete(_ word: String) async throws {
        clock.advance(by: 1)
        let entry = await repository.allEntries().first { $0.word == word }
        try await repository.delete(id: try XCTUnwrap(entry).id)
    }

    func words() async -> [String] { await repository.allEntries().map(\.word).sorted() }

    func backupCount() -> Int {
        (try? fixture.directory.fileNames(in: fixture.directory.paths.backupsDirectory).count) ?? 0
    }
}
