import Foundation
import XCTest
@testable import VocabCore

/// I8b.1, I8b.5 і вимоги з перевірки I8a — вхід, перше підключення, відключення, секрети.
final class DropboxAccountManagerTests: XCTestCase {
    private var dropbox = FakeDropbox()
    private var devices: [SyncDevice] = []

    override func setUp() async throws {
        try await super.setUp()
        dropbox = FakeDropbox()
        dropbox.install()
    }

    override func tearDown() async throws {
        devices.forEach { $0.fixture.directory.remove() }
        devices = []
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    private func makeDevice(secrets: SecretStore = InMemorySecretStore()) async throws -> SyncDevice {
        let device = try await SyncDevice(secrets: secrets)
        devices.append(device)
        return device
    }

    private func assertThrows<T>(_ expected: SyncError, line: UInt = #line, _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? SyncError, expected, line: line)
        }
    }

    private func setRemote(_ words: String..., deletions: [EntryDeletion] = []) throws {
        try dropbox.setFile(SyncState(entries: words.map { TestFixtures.entry(word: $0) }, deletions: deletions))
    }

    // MARK: Перше підключення

    func testBothNonEmptyAsksAndChangesNothing() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try setRemote("swim", "fly")
        let remote = dropbox.file()
        let result = try await device.login()
        XCTAssertEqual(result, .needsChoice(localCount: 1, remoteCount: 2))
        let words = await device.words()
        XCTAssertEqual(words, ["run"])
        XCTAssertEqual(dropbox.file(), remote)
        XCTAssertEqual(device.backupCount(), 0)
        XCTAssertNil(device.settings.syncConnection)
        XCTAssertNil(try device.secrets.readSecret(for: .dropboxRefreshToken))

        try await device.manager.cancelLogin()
        XCTAssertTrue(dropbox.isRevoked)
        XCTAssertNil(device.settings.syncConnection)
        await assertThrows(.loginNotStarted) { try await device.manager.finishLogin(choice: .merge) }
        let status = await device.service.currentStatus
        XCTAssertEqual(status.phase, .disconnected)
    }

    func testMergeChoice() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try setRemote("swim")
        try await device.login()
        let result = try await device.manager.finishLogin(choice: .merge)
        XCTAssertEqual(result, .connected)
        let words = await device.words()
        XCTAssertEqual(words, ["run", "swim"])
        XCTAssertEqual(try dropbox.words(), ["run", "swim"])
        XCTAssertEqual(device.backupCount(), 1)
        XCTAssertEqual(device.settings.syncConnection, SyncConnection(
            target: SyncTarget(appKey: FakeDropbox.appKey, accountID: "dbid:owner", dictionaryName: "dictionary"),
            accountName: "Test User", isActive: true
        ))
        XCTAssertEqual(try device.secrets.readSecret(for: .dropboxRefreshToken), FakeDropbox.refreshToken)
    }

    func testTakeRemoteReplacesLocalWithoutDeletions() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try await device.add("eat")
        try await device.delete("eat")
        try setRemote("swim", "eat")
        let remote = dropbox.file()
        try await device.login()
        _ = try await device.manager.finishLogin(choice: .takeRemote)
        let state = try await device.repository.syncState()
        XCTAssertEqual(state.entries.map(\.word).sorted(), ["eat", "swim"])
        XCTAssertEqual(state.deletions, [])
        XCTAssertEqual(dropbox.file(), remote)
        XCTAssertEqual(device.backupCount(), 1)
    }

    func testBackupFailureStopsConnection() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try setRemote("swim")
        try await device.login()
        device.fixture.fileSystem.fail(.copyItem)
        do {
            _ = try await device.manager.finishLogin(choice: .takeRemote)
            XCTFail("expected failure")
        } catch {
            guard case .localStorage? = error as? SyncError else { return XCTFail("\(error)") }
        }
        let words = await device.words()
        XCTAssertEqual(words, ["run"])
        XCTAssertNil(device.settings.syncConnection)
        XCTAssertNil(try device.secrets.readSecret(for: .dropboxRefreshToken))

        device.fixture.fileSystem.stopFailing()
        let retried = try await device.manager.finishLogin(choice: .merge)
        XCTAssertEqual(retried, .connected)
    }

    func testSaveFailureLeavesDeviceDisconnected() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try setRemote("swim")
        try await device.login()
        device.fixture.fileSystem.fail(.writeData)
        do {
            _ = try await device.manager.finishLogin(choice: .merge)
            XCTFail("expected failure")
        } catch {}
        let words = await device.words()
        XCTAssertEqual(words, ["run"])
        XCTAssertNil(device.settings.syncConnection)
        XCTAssertNil(try device.secrets.readSecret(for: .dropboxRefreshToken))
        XCTAssertEqual(try dropbox.words(), ["swim"])
    }

    /// Новий вхід з активним підключенням: токен уже замінено, тож старе підключення не має діяти з ним далі.
    func testSaveFailureDuringSwitchStopsOldConnection() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try await device.login()
        try dropbox.setFile(SyncState(entries: [TestFixtures.entry(word: "swim")]), path: "/other.json")
        device.settings.syncDictionaryName = "other"
        let question = try await device.login()
        XCTAssertEqual(question, .needsChoice(localCount: 1, remoteCount: 1))
        var status = await device.service.currentStatus
        XCTAssertEqual(status.phase, .idle, "до вибору старе підключення діє")

        device.fixture.fileSystem.fail(.writeData)
        do {
            _ = try await device.manager.finishLogin(choice: .merge)
            XCTFail("expected failure")
        } catch {}
        device.fixture.fileSystem.stopFailing()
        XCTAssertNil(device.settings.syncConnection)
        XCTAssertNil(try device.secrets.readSecret(for: .dropboxRefreshToken))
        status = await device.service.currentStatus
        XCTAssertEqual(status.phase, .disconnected)
        let requests = MockURLProtocol.requestCount
        await device.service.sync()
        XCTAssertEqual(MockURLProtocol.requestCount, requests)
        let words = await device.words()
        XCTAssertEqual(words, ["run"])
    }

    func testKeychainFailureStopsConnection() async throws {
        let device = try await makeDevice(secrets: BrokenSecretStore())
        try await device.add("run")
        do {
            try await device.login()
            XCTFail("expected failure")
        } catch {
            guard case .secretStorage? = error as? SyncError else { return XCTFail("\(error)") }
        }
        XCTAssertNil(device.settings.syncConnection)
        XCTAssertNil(dropbox.file())
    }

    // MARK: Видалення і різні словники

    func testOldDeletionsDoNotAffectAnotherDictionary() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try await device.login()
        device.clock.advance(by: 60)
        try await device.delete("run")
        await device.service.sync()
        XCTAssertEqual(try dropbox.words(), [])
        try await device.manager.disconnect()

        // Інша назва словника: там `run` — чужий запис, старіший за локальне видалення.
        try dropbox.setFile(SyncState(entries: [TestFixtures.entry(word: "run")]), path: "/other.json")
        device.settings.syncDictionaryName = "other"
        let result = try await device.login()
        XCTAssertEqual(result, .connected)
        let words = await device.words()
        XCTAssertEqual(words, ["run"])
        XCTAssertEqual(try dropbox.words("/other.json"), ["run"])
    }

    func testOtherAccountAsksAgain() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try await device.login()
        try await device.manager.disconnect()
        dropbox.accountID = "dbid:other"
        try setRemote("swim")
        let result = try await device.login()
        XCTAssertEqual(result, .needsChoice(localCount: 1, remoteCount: 1))
    }

    func testReconnectToSameDictionaryKeepsDeletionsWithoutQuestion() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try await device.add("swim")
        try await device.login()
        try await device.manager.disconnect()
        device.clock.advance(by: 60)
        try await device.delete("run")
        device.settings.syncDictionaryName = "Dictionary" // Dropbox не розрізняє регістр
        dropbox.setFile(try XCTUnwrap(dropbox.file()), path: "/Dictionary.json")
        let result = try await device.login()
        XCTAssertEqual(result, .connected)
        XCTAssertEqual(try dropbox.words("/Dictionary.json"), ["swim"])
    }

    /// «Об'єднати»: позначка видалення з чужого словника не стирає слово, яке є лише тут.
    func testMergeKeepsLocalWordDeletedInOtherDictionary() async throws {
        let device = try await makeDevice()
        let local = try await device.add("run")
        let deletion = EntryDeletion(
            id: UUID(), languagePair: "en-uk", key: "run", deletedAt: local.updatedAt.addingTimeInterval(1000)
        )
        try setRemote("swim", deletions: [deletion])
        try await device.login()
        _ = try await device.manager.finishLogin(choice: .merge)
        let words = await device.words()
        XCTAssertEqual(words, ["run", "swim"])
        XCTAssertEqual(try dropbox.words(), ["run", "swim"])
    }

    // MARK: Відключення і перезапуск

    func testDisconnectRemovesTokenAndKeepsBothDictionaries() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try await device.login()
        let revoked = try await device.manager.disconnect()
        XCTAssertTrue(revoked)
        XCTAssertTrue(dropbox.isRevoked)
        XCTAssertNil(try device.secrets.readSecret(for: .dropboxRefreshToken))
        XCTAssertEqual(device.settings.syncConnection?.isActive, false)
        let words = await device.words()
        XCTAssertEqual(words, ["run"])
        XCTAssertEqual(try dropbox.words(), ["run"])

        let requests = MockURLProtocol.requestCount
        await device.relaunch()
        await device.service.sync()
        XCTAssertEqual(MockURLProtocol.requestCount, requests)
    }

    func testOfflineDisconnectStillRemovesToken() async throws {
        let device = try await makeDevice()
        try await device.login()
        dropbox.enqueue("revoke", ClaudeFixtures.urlError(.notConnectedToInternet))
        let revoked = try await device.manager.disconnect()
        XCTAssertFalse(revoked)
        XCTAssertNil(try device.secrets.readSecret(for: .dropboxRefreshToken))
        let status = await device.service.currentStatus
        XCTAssertEqual(status.phase, .disconnected)
    }

    func testRelaunchRestoresConnection() async throws {
        let device = try await makeDevice()
        try await device.login()
        await device.relaunch()
        try await device.add("run")
        let status = await device.service.sync()
        XCTAssertNil(status.lastError)
        XCTAssertEqual(try dropbox.words(), ["run"])
    }

    func testRelaunchWithoutTokenAsksToSignInAndReconnects() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        try await device.login()
        try device.secrets.deleteSecret(for: .dropboxRefreshToken)
        await device.relaunch()
        let status = await device.service.currentStatus
        XCTAssertEqual(status.lastError, .signInRequired)
        let result = try await device.login()
        XCTAssertEqual(result, .connected)
    }

    func testOrphanTokenIsRemovedAtStart() async throws {
        let device = try await makeDevice()
        try device.secrets.writeSecret("orphan-token", for: .dropboxRefreshToken)
        await device.relaunch()
        XCTAssertNil(try device.secrets.readSecret(for: .dropboxRefreshToken))
    }

    // MARK: Вхід

    func testInvalidInput() async throws {
        let device = try await makeDevice()
        await assertThrows(.loginNotStarted) { try await device.manager.finishLogin(code: FakeDropbox.code) }
        device.settings.dropboxAppKey = nil
        await assertThrows(.invalidAppKey) { try await device.manager.beginLogin() }
        device.settings.dropboxAppKey = FakeDropbox.appKey
        device.settings.syncDictionaryName = "../x"
        await assertThrows(.invalidDictionaryName) { try await device.manager.beginLogin() }
    }

    func testWrongCodeThenCorrectCode() async throws {
        let device = try await makeDevice()
        _ = try await device.manager.beginLogin()
        await assertThrows(.invalidLoginCode) { try await device.manager.finishLogin(code: "  ") }
        await assertThrows(.invalidLoginCode) { try await device.manager.finishLogin(code: "WRONG-CODE") }
        let result = try await device.manager.finishLogin(code: " \(FakeDropbox.code)\n")
        XCTAssertEqual(result, .connected)
    }

    func testNetworkFailureAfterExchangeDoesNotReuseCode() async throws {
        let device = try await makeDevice()
        _ = try await device.manager.beginLogin()
        dropbox.enqueue("get_current_account", ClaudeFixtures.urlError(.timedOut))
        await assertThrows(.timeout) { try await device.manager.finishLogin(code: FakeDropbox.code) }
        let result = try await device.manager.finishLogin(code: FakeDropbox.code)
        XCTAssertEqual(result, .connected)
        XCTAssertEqual(dropbox.count("token"), 1)
    }

    func testCorruptedRemoteStopsConnection() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        dropbox.setFile(Data("broken".utf8))
        await assertThrows(.remoteInvalid) { try await device.login() }
        XCTAssertNil(device.settings.syncConnection)
        XCTAssertEqual(dropbox.file(), Data("broken".utf8))
    }

    // MARK: I8b.5 Секрети

    func testSecretsStayOutOfLogsErrorsSettingsAndDictionary() async throws {
        let device = try await makeDevice()
        try await device.add("run")
        let url = try await device.manager.beginLogin()
        let verifier = try XCTUnwrap(device.registeredSecrets.first)
        XCTAssertFalse(url.absoluteString.contains(verifier))
        // Сервер повторює надіслані дані в тексті помилок.
        var errors: [Error] = []
        do { _ = try await device.manager.finishLogin(code: "WRONG-CODE-123456") } catch { errors.append(error) }
        _ = try await device.manager.finishLogin(code: FakeDropbox.code)
        let access = try XCTUnwrap(device.registeredSecrets.first { $0.hasPrefix("ACCESS-TOKEN") })
        dropbox.enqueue("download", FakeDropbox.json(
            409, ["error_summary": "other/\(access)/\(FakeDropbox.refreshToken)"]
        ))
        let status = await device.service.sync()
        errors.append(try XCTUnwrap(status.lastError))
        dropbox.expireAccessTokens()
        await device.service.sync()

        let secrets = device.registeredSecrets
        XCTAssertTrue(Set([verifier, FakeDropbox.code, FakeDropbox.refreshToken, access]).isSubset(of: Set(secrets)))
        XCTAssertGreaterThanOrEqual(secrets.filter { $0.hasPrefix("ACCESS-TOKEN") }.count, 2)

        XCTAssertFalse(device.logs.text.isEmpty)
        XCTAssertFalse(device.logs.text.contains(RedactingLogger.redactedMarker), "код не має навіть намагатися")
        let connection = try JSONEncoder().encode(device.settings.syncConnection)
        let places = [
            device.logs.text,
            errors.map { "\($0) \(($0 as? SyncError)?.userMessage ?? "")" }.joined(),
            String(decoding: try device.fixture.readRaw(), as: UTF8.self),
            String(decoding: try XCTUnwrap(dropbox.file()), as: UTF8.self),
            String(decoding: connection, as: UTF8.self),
        ]
        for secret in secrets {
            for place in places { XCTAssertFalse(place.contains(secret)) }
        }
        XCTAssertFalse(device.logs.text.contains("run"), "слова користувача не потрапляють у журнал")
    }

    func testErrorsHaveTextInBothLanguages() {
        let errors: [SyncError] = [
            .notConnected, .offline, .timeout, .server(status: 500), .rateLimited(retryAfter: 1), .signInRequired,
            .missingScope("files.content.write"), .insufficientSpace, .conflict, .remoteInvalid, .remoteNewerSchema(2),
            .invalidAppKey, .invalidDictionaryName, .invalidLoginCode, .loginNotStarted, .busy,
            .rejected(status: 409, message: "x"), .rejected(status: 404, message: ""), .transport("x"),
        ]
        for error in errors {
            for language in AppLanguage.allCases {
                let text = error.userMessage(in: language)
                XCTAssertFalse(text.isEmpty)
                XCTAssertFalse(text.contains("{"), text)
            }
        }
    }

    func testSettingsPersistence() throws {
        let suite = "VocabCoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UserDefaultsSettingsStore(defaults: defaults)
        XCTAssertNil(first.dropboxAppKey)
        XCTAssertEqual(first.syncDictionaryName, "dictionary")
        XCTAssertNil(first.syncConnection)
        let connection = SyncConnection(
            target: SyncTarget(appKey: "k", accountID: "a", dictionaryName: "d"), accountName: "n", isActive: true
        )
        first.dropboxAppKey = " key "
        first.syncDictionaryName = "other"
        first.syncConnection = connection
        first.lastSyncedAt = TestDates.reference
        let second = UserDefaultsSettingsStore(defaults: defaults)
        XCTAssertEqual(second.dropboxAppKey, "key")
        XCTAssertEqual(second.syncDictionaryName, "other")
        XCTAssertEqual(second.syncConnection, connection)
        XCTAssertEqual(second.lastSyncedAt, TestDates.reference)
        second.syncConnection = nil
        second.lastSyncedAt = nil
        XCTAssertNil(first.syncConnection)
        XCTAssertNil(first.lastSyncedAt)
    }
}

private struct BrokenSecretStore: SecretStore {
    func readSecret(for key: SecretKey) throws -> String? { nil }
    func writeSecret(_ value: String, for key: SecretKey) throws { throw SecretStoreError.keychain(status: -1) }
    func deleteSecret(for key: SecretKey) throws {}
}
