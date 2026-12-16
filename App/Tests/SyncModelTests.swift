import CryptoKit
import Foundation
import XCTest
import VocabCore
@testable import VocabApp

/// Dropbox і Claude за одним транспортом: файл у пам'яті та порядок запитів.
private final class FakeCloud: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (data: Data, revision: Int)] = [:]
    private var revision = 0
    private var recorded: [String] = []
    private var failures: [String: Int] = [:]
    var grantedScope: String?
    /// download відповідає 401 `missing_scope`.
    var missingScope = false

    var calls: [String] { locked { recorded } }
    func count(_ name: String) -> Int { calls.filter { $0 == name }.count }
    func fail(_ name: String, status: Int) { locked { failures[name] = status } }
    func file(_ path: String = "/dictionary.json") -> Data? { locked { files[path]?.data } }
    func setFile(_ entries: [Entry], path: String = "/dictionary.json") throws {
        let data = try JSONCoding.makeEncoder().encode(DictionaryFile(entries: entries))
        locked { revision += 1; files[path] = (data, revision) }
    }
    func words(_ path: String = "/dictionary.json") throws -> [String] {
        guard let data = file(path) else { return [] }
        return try JSONCoding.makeDecoder().decode(DictionaryFile.self, from: data).entries.map(\.word).sorted()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let name = url.lastPathComponent
        locked { recorded.append(name) }
        let (status, headers, body) = try locked { try reply(name, request) }
        let response = try XCTUnwrap(
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        )
        return (body, response)
    }

    private func reply(_ name: String, _ request: URLRequest) throws -> (Int, [String: String], Data) {
        func json(_ status: Int, _ object: [String: Any]) throws -> (Int, [String: String], Data) {
            (status, [:], try JSONSerialization.data(withJSONObject: object))
        }
        if let status = failures.removeValue(forKey: name) { return try json(status, [:]) }
        let argument = try request.value(forHTTPHeaderField: "Dropbox-API-Arg").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        } ?? nil
        let path = argument?["path"] as? String ?? ""
        switch name {
        case "token":
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            guard body.contains("GOOD-CODE") || body.contains("REFRESH") else {
                return try json(400, ["error": "invalid_grant"])
            }
            var reply: [String: Any] = ["access_token": "ACCESS", "expires_in": 14400, "refresh_token": "REFRESH"]
            if let grantedScope { reply["scope"] = grantedScope }
            return try json(200, reply)
        case "get_current_account":
            return try json(200, ["account_id": "dbid:1", "name": ["display_name": "Test User"]])
        case "download" where missingScope:
            return try json(401, [
                "error_summary": "missing_scope/", "error": [".tag": "missing_scope", "required_scope": "files.content.read"],
            ])
        case "download":
            guard let file = files[path] else { return try json(409, ["error_summary": "path/not_found/"]) }
            return (200, ["Dropbox-API-Result": "{\"rev\": \"\(file.revision)\"}"], file.data)
        case "upload":
            revision += 1
            files[path] = (request.httpBody ?? Data(), revision)
            return try json(200, [:])
        case "revoke":
            return (200, [:], Data("null".utf8))
        default:
            // Claude: відповідь не важлива, лише факт і порядок запиту.
            return try json(400, [:])
        }
    }
}

/// Keychain, який відповідає із затримкою.
private final class SlowSecretStore: SecretStore {
    private let base: SecretStore
    init(_ base: SecretStore) { self.base = base }
    func readSecret(for key: SecretKey) throws -> String? {
        Thread.sleep(forTimeInterval: 0.3)
        return try base.readSecret(for: key)
    }
    func writeSecret(_ value: String, for key: SecretKey) throws { try base.writeSecret(value, for: key) }
    func deleteSecret(for key: SecretKey) throws { try base.deleteSecret(for: key) }
}

/// I8c — розділ Налаштувань, тригери і порядок «синхронізація → черга» на Mac.
@MainActor
final class SyncModelTests: XCTestCase {
    private struct Fixture {
        let cloud: FakeCloud
        let repository: DictionaryRepository
        let settings: InMemorySettingsStore
        let secrets: InMemorySecretStore
        let sync: SyncModel
        let model: AppModel
        let paths: AppPaths
    }

    private func entry(_ word: String, status: EntryStatus = .ready, age: TimeInterval = 1000) -> Entry {
        let date = Date().addingTimeInterval(-age)
        return Entry(
            languagePair: LanguagePairRegistry.defaultPairID, word: word,
            translations: status == .ready ? ["переклад"] : [], status: status, createdAt: date, updatedAt: date
        )
    }

    private func makeFixture(
        _ entries: [Entry] = [], start: Bool = true, changeDelay: TimeInterval = 60
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncModelTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(applicationSupportDirectory: directory)
        let backups = BackupManager(
            directory: paths.backupsDirectory, fileSystem: LocalFileSystem(), dateProvider: SystemDateProvider()
        )
        let store = FileDictionaryStore(
            fileURL: paths.dictionaryURL, fileSystem: LocalFileSystem(), dateProvider: SystemDateProvider(),
            backups: backups
        )
        if !entries.isEmpty { try store.save(DictionaryFile(entries: entries)) }
        let repository = DictionaryRepository(store: store, dateProvider: SystemDateProvider())
        let settings = InMemorySettingsStore()
        let secrets = InMemorySecretStore()
        try secrets.writeSecret("test-key", for: .anthropicAPIKey)
        let cloud = FakeCloud()
        let claude = ClaudeServices.make(
            repository: repository, secrets: secrets, settings: settings, transport: cloud,
            logSink: OSLogSink(category: "tests")
        )
        let dictionaryURL = paths.dictionaryURL
        let sync = SyncModel.make(
            repository: repository, settings: settings, secrets: secrets, transport: cloud, logger: nil,
            registerSecret: { _ in }, backup: { try backups.backupBeforeReplacing(dictionaryURL) },
            changeDelay: changeDelay
        )
        let model = AppModel(
            repository: repository, claude: claude,
            transfer: DictionaryTransferService(repository: repository, store: store, backups: backups),
            sync: sync
        )
        await model.load()
        XCTAssertTrue(model.isLoaded)
        if start { await sync.start() }
        return Fixture(
            cloud: cloud, repository: repository, settings: settings, secrets: secrets, sync: sync, model: model,
            paths: paths
        )
    }

    private func connect(_ sync: SyncModel) async {
        sync.appKeyInput = " testkey "
        _ = await sync.connect()
        sync.codeInput = "GOOD-CODE"
        await sync.confirmCode()
    }

    private func eventually(_ condition: () async -> Bool, line: UInt = #line) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition not met", line: line)
    }

    func testHasherMatchesStandardVector() {
        let hex = CryptoSHA256Hasher().sha256(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    // MARK: Підключення

    func testConnectUploadsDictionary() async throws {
        let fixture = try await makeFixture([entry("run")])
        let sync = fixture.sync
        XCTAssertFalse(sync.isConnected)
        sync.appKeyInput = " testkey "
        sync.dictionaryNameInput = ""
        let page = await sync.connect()
        XCTAssertEqual(page?.host, "www.dropbox.com")
        XCTAssertEqual(sync.step, try .enteringCode(page: XCTUnwrap(page)))
        XCTAssertEqual(sync.appKeyInput, "testkey")
        XCTAssertEqual(sync.dictionaryNameInput, "dictionary")

        sync.codeInput = "BAD"
        await sync.confirmCode()
        XCTAssertEqual(sync.message, SyncError.invalidLoginCode.userMessage)
        XCTAssertEqual(sync.step, try .enteringCode(page: XCTUnwrap(page)), "код можна ввести ще раз")

        sync.codeInput = "GOOD-CODE"
        await sync.confirmCode()
        XCTAssertNil(sync.message)
        XCTAssertEqual(sync.step, .none)
        XCTAssertEqual(sync.codeInput, "")
        XCTAssertTrue(sync.isConnected)
        XCTAssertEqual(sync.connection?.accountName, "Test User")
        XCTAssertEqual(try fixture.cloud.words(), ["run"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.paths.backupsDirectory.path).count, 1)
        await eventually { sync.status.lastSyncedAt != nil && !sync.isSyncing }
    }

    func testInvalidSettingsShowMessageAndDoNotOpenPage() async throws {
        let fixture = try await makeFixture()
        fixture.sync.appKeyInput = "bad key"
        var page = await fixture.sync.connect()
        XCTAssertNil(page)
        XCTAssertEqual(fixture.sync.message, SyncError.invalidAppKey.userMessage)
        fixture.sync.appKeyInput = "testkey"
        fixture.sync.dictionaryNameInput = "my/words"
        page = await fixture.sync.connect()
        XCTAssertNil(page)
        XCTAssertEqual(fixture.sync.message, SyncError.invalidDictionaryName.userMessage)
        XCTAssertEqual(fixture.sync.step, .none)
        XCTAssertEqual(fixture.cloud.calls, [])
    }

    func testChoiceMergeTakeRemoteAndCancel() async throws {
        for choice in [FirstSyncChoice.merge, .takeRemote, nil] {
            let fixture = try await makeFixture([entry("run")])
            try fixture.cloud.setFile([entry("swim"), entry("fly")])
            await connect(fixture.sync)
            XCTAssertEqual(fixture.sync.step, .choosing(localCount: 1, remoteCount: 2))
            XCTAssertFalse(fixture.sync.isConnected)
            if let choice {
                await fixture.sync.choose(choice)
            } else {
                await fixture.sync.cancelConnecting()
            }
            XCTAssertEqual(fixture.sync.step, .none)
            XCTAssertNil(fixture.sync.message)
            XCTAssertEqual(fixture.sync.isConnected, choice != nil)
            let words = await fixture.repository.allEntries().map(\.word).sorted()
            switch choice {
            case .merge?: XCTAssertEqual(words, ["fly", "run", "swim"])
            case .takeRemote?: XCTAssertEqual(words, ["fly", "swim"])
            case nil: XCTAssertEqual(words, ["run"])
            }
            XCTAssertEqual(try fixture.cloud.words(), choice == .merge ? ["fly", "run", "swim"] : ["fly", "swim"])
        }
    }

    func testDisconnectKeepsWordsAndUnlocksSettings() async throws {
        let fixture = try await makeFixture([entry("run")])
        await connect(fixture.sync)
        await fixture.sync.disconnect()
        XCTAssertFalse(fixture.sync.isConnected)
        XCTAssertNil(fixture.sync.message)
        XCTAssertNil(try fixture.secrets.readSecret(for: .dropboxRefreshToken))
        XCTAssertEqual(fixture.model.entries.map(\.word), ["run"])
        XCTAssertEqual(fixture.sync.appKeyInput, "testkey")

        await connect(fixture.sync)
        fixture.cloud.fail("revoke", status: 500)
        await fixture.sync.disconnect()
        XCTAssertEqual(fixture.sync.message, L10n.text(.syncRevokeFailed))
    }

    func testRevokedAccessAsksToSignInAgainWithSameSettings() async throws {
        let fixture = try await makeFixture([entry("run")])
        let sync = fixture.sync
        await connect(sync)
        fixture.cloud.fail("download", status: 401)
        fixture.cloud.fail("token", status: 400)
        await sync.syncNow()
        XCTAssertTrue(sync.isConnected)

        try fixture.secrets.deleteSecret(for: .dropboxRefreshToken)
        let relaunched = SyncModel.make(
            repository: fixture.repository, settings: fixture.settings, secrets: fixture.secrets,
            transport: fixture.cloud, logger: nil, registerSecret: { _ in }, backup: {}
        )
        await relaunched.start()
        await eventually { relaunched.needsSignIn }
        relaunched.appKeyInput = "otherkey"
        let page = await relaunched.connect()
        XCTAssertEqual(page?.query?.contains("client_id=testkey"), true, "App key змінюється лише після відключення")
        relaunched.codeInput = "GOOD-CODE"
        await relaunched.confirmCode()
        XCTAssertEqual(relaunched.step, .none, "той самий словник — без запитання")
        await eventually { !relaunched.needsSignIn }
    }

    func testMissingPermissionReturnsToStart() async throws {
        let fixture = try await makeFixture([entry("run")])
        fixture.cloud.grantedScope = "account_info.read files.content.read"
        await connect(fixture.sync)
        XCTAssertEqual(fixture.sync.step, .none, "код уже використано")
        XCTAssertEqual(fixture.sync.message, SyncError.missingScope("files.content.write").userMessage)
        XCTAssertFalse(fixture.sync.isConnected)

        fixture.cloud.grantedScope = nil
        await connect(fixture.sync)
        fixture.cloud.missingScope = true
        await fixture.sync.syncNow()
        await eventually { fixture.sync.needsSignIn }
    }

    // MARK: Тригери

    func testStartupAndNetworkSyncBeforeQueue() async throws {
        let fixture = try await makeFixture([entry("swim")])
        await connect(fixture.sync)
        for trigger in [ProcessingTrigger.startup, .network] {
            _ = try? await fixture.repository.add(
                EntryDraft(word: "word \(trigger)", languagePair: LanguagePairRegistry.defaultPairID, status: .pending)
            )
            let before = fixture.cloud.calls.count
            await fixture.model.processPending(trigger: trigger)
            let calls = fixture.cloud.calls.dropFirst(before)
            let download = try XCTUnwrap(calls.firstIndex(of: "download"))
            let claude = try XCTUnwrap(calls.firstIndex(of: "messages"))
            XCTAssertLessThan(download, claude)
        }
    }

    func testWordTranslatedOnOtherDeviceIsNotRequested() async throws {
        let fixture = try await makeFixture()
        await connect(fixture.sync)
        _ = try await fixture.repository.add(
            EntryDraft(word: "run", languagePair: LanguagePairRegistry.defaultPairID, status: .pending)
        )
        try fixture.cloud.setFile([entry("run")])
        await fixture.model.processPending(trigger: .startup)
        XCTAssertEqual(fixture.cloud.count("messages"), 0)
        let entries = await fixture.repository.allEntries()
        XCTAssertEqual(entries.map(\.status), [.ready])
    }

    func testChangeIsUploadedWithoutUserAction() async throws {
        let fixture = try await makeFixture(changeDelay: 0.05)
        await connect(fixture.sync)
        _ = await fixture.model.addManual(
            EntryDraft(word: "run", languagePair: LanguagePairRegistry.defaultPairID, translations: ["бігти"], status: .ready)
        )
        await eventually { (try? fixture.cloud.words()) == ["run"] }
    }

    /// Мережа відновилася, поки Keychain ще віддає токен.
    func testQueueWaitsForRestore() async throws {
        let fixture = try await makeFixture()
        await connect(fixture.sync)
        let relaunched = SyncModel.make(
            repository: fixture.repository, settings: fixture.settings, secrets: SlowSecretStore(fixture.secrets),
            transport: fixture.cloud, logger: nil, registerSecret: { _ in }, backup: {}
        )
        let starting = Task { await relaunched.start() }
        await Task.yield()
        let before = fixture.cloud.count("download")
        await eventually {
            await relaunched.syncBeforeQueue()
            return fixture.cloud.count("download") > before
        }
        await starting.value
        XCTAssertEqual(fixture.cloud.count("download"), before + 1)
    }

    func testNoRequestsWhenNotConnected() async throws {
        let fixture = try await makeFixture([entry("run")])
        await fixture.sync.syncNow()
        await fixture.sync.syncBeforeQueue()
        await fixture.model.processPending(trigger: .startup)
        XCTAssertEqual(fixture.cloud.calls, [])
    }

    func testSyncNowDownloadsForeignWord() async throws {
        let fixture = try await makeFixture([entry("run")])
        await connect(fixture.sync)
        try fixture.cloud.setFile([entry("run"), entry("swim")])
        await fixture.sync.syncNow()
        await eventually { Set(fixture.model.entries.map(\.word)) == ["run", "swim"] }
    }

    // MARK: Імпорт і редактор

    func testReplaceImportOverridesDropbox() async throws {
        let fixture = try await makeFixture([entry("run"), entry("swim")])
        await connect(fixture.sync)
        // Файл старіший за словник: без `overridingSync` перемогла б версія з Dropbox.
        var imported = try XCTUnwrap(fixture.model.entries.first { $0.word == "run" })
        imported.translations = ["імпорт"]
        imported.updatedAt = imported.updatedAt.addingTimeInterval(-5000)
        let url = fixture.paths.dictionaryURL.deletingLastPathComponent().appendingPathComponent("import.json")
        try JSONCoding.makeEncoder().encode(DictionaryFile(entries: [imported])).write(to: url)
        let report = await fixture.model.import(from: url, mode: .replace)
        XCTAssertNotNil(report)
        await fixture.sync.syncNow()
        let entries = await fixture.repository.allEntries()
        XCTAssertEqual(entries.map(\.word), ["run"])
        XCTAssertEqual(entries.first?.translations, ["імпорт"])
        XCTAssertEqual(try fixture.cloud.words(), ["run"])
    }

    func testEditorSavesAfterEntryWasReplacedBySync() async throws {
        let opened = entry("run")
        let fixture = try await makeFixture([opened])
        await connect(fixture.sync)
        let foreign = entry("run", age: 10)
        try fixture.cloud.setFile([foreign])
        await fixture.sync.syncNow()
        var edited = opened
        edited.translations = ["з редактора"]
        let saved = await fixture.model.update(edited, openedFrom: opened)
        XCTAssertEqual(saved?.id, foreign.id)
        XCTAssertNil(fixture.model.operationError)
        await fixture.sync.syncNow()
        let entries = await fixture.repository.allEntries()
        XCTAssertEqual(entries.map(\.translations), [["з редактора"]])
    }
}
