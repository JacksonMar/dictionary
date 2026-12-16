import Foundation
import XCTest
import VocabCore
@testable import VocabMobile

/// Keychain, недоступний, поки екран заблоковано.
private final class LockableSecretStore: SecretStore, @unchecked Sendable {
    let base: SecretStore
    var isLocked = false
    init(_ base: SecretStore) { self.base = base }
    func readSecret(for key: SecretKey) throws -> String? {
        if isLocked { throw MobileTestError(reason: "locked") }
        return try base.readSecret(for: key)
    }
    func writeSecret(_ value: String, for key: SecretKey) throws { try base.writeSecret(value, for: key) }
    func deleteSecret(for key: SecretKey) throws { try base.deleteSecret(for: key) }
}

/// I8d — тригери синхронізації на iPhone та iPad, порядок «синхронізація → inbox → черга», фонові задачі.
@MainActor
final class MobileSyncTests: XCTestCase {
    /// «Пристрій», який можна перезапустити: дані, налаштування і Keychain лишаються.
    private struct Device {
        let directory: URL
        let cloud = FakeCloud()
        let settings = InMemorySettingsStore()
        let secrets = LockableSecretStore(InMemorySecretStore(values: [.anthropicAPIKey: "test-key"]))

        var inbox: URL { directory.appendingPathComponent("Inbox", isDirectory: true) }

        @MainActor
        func launch(changeDelay: TimeInterval = 60) -> MobileAppModel {
            MobileAppModel(container: AppContainer(
                paths: AppPaths(applicationSupportDirectory: directory.appendingPathComponent("Data")),
                settings: settings,
                secrets: secrets,
                transport: cloud,
                inboxDirectory: inbox,
                syncTransport: cloud,
                syncChangeDelay: changeDelay
            ))
        }
    }

    private func makeDevice() -> Device { Device(directory: makeTemporaryDirectory(self)) }

    private func entry(_ word: String, age: TimeInterval = 1000) -> Entry {
        let date = Date().addingTimeInterval(-age)
        return Entry(
            languagePair: LanguagePairRegistry.defaultPairID, word: word, translations: ["переклад"], status: .ready,
            createdAt: date, updatedAt: date
        )
    }

    private func draft(_ word: String, status: EntryStatus = .ready) -> EntryDraft {
        EntryDraft(
            word: word, languagePair: LanguagePairRegistry.defaultPairID,
            translations: status == .ready ? ["переклад"] : [], status: status
        )
    }

    private func connect(_ model: MobileAppModel, line: UInt = #line) async throws {
        let sync = try XCTUnwrap(model.sync, line: line)
        await model.start()
        sync.appKeyInput = "testkey"
        _ = await sync.connect()
        sync.codeInput = "GOOD-CODE"
        await sync.confirmCode()
        XCTAssertTrue(sync.isConnected, sync.message ?? "", line: line)
    }

    private func runner(_ model: MobileAppModel) throws -> NoopBackgroundTaskRunner {
        try XCTUnwrap(model.container.backgroundTasks as? NoopBackgroundTaskRunner)
    }

    private func eventually(_ condition: () async -> Bool, line: UInt = #line) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition not met", line: line)
    }

    // MARK: Активація

    func testActivationSyncsBeforeInboxAndQueue() async throws {
        let device = makeDevice()
        try await connect(device.launch())
        // Обидва слова вже перекладено на Mac.
        try device.cloud.setFile([entry("run"), entry("swim")])
        let model = device.launch()
        await model.start()
        _ = try await model.container.repository.add(draft("run", status: .pending))
        let saved = ShareInboxWriter.save(
            ShareTextExtractor.extract(from: [.plainText("swim")]), directory: device.inbox, now: Date()
        )
        XCTAssertEqual(saved, .saved(truncated: false))

        await model.becameActive()
        XCTAssertEqual(device.cloud.count("messages"), 0)
        XCTAssertEqual(model.inboxReport, InboxIngestReport(duplicates: 1))
        XCTAssertEqual(model.entries.map(\.word).sorted(), ["run", "swim"])
        XCTAssertEqual(model.entries.map(\.status), [.ready, .ready])

        _ = try await model.container.repository.add(draft("fly", status: .pending))
        let before = device.cloud.calls.count
        await model.becameActive()
        let calls = device.cloud.calls.dropFirst(before)
        XCTAssertLessThan(
            try XCTUnwrap(calls.firstIndex(of: "download")), try XCTUnwrap(calls.firstIndex(of: "messages"))
        )
        XCTAssertTrue(try runner(model).startedNames.contains("VocabSync"))
    }

    /// Застосунок запущено при заблокованому екрані (Siri), потім відкрито.
    func testActivationRestoresConnectionAfterLockedKeychain() async throws {
        let device = makeDevice()
        try await connect(device.launch())
        try device.cloud.setFile([entry("run")])
        device.secrets.isLocked = true
        let model = device.launch()
        await model.start()
        await model.sync?.start()
        device.secrets.isLocked = false
        await model.becameActive()
        XCTAssertEqual(model.entries.map(\.word), ["run"])
    }

    // MARK: Зміни

    func testChangeIsSentWhenAppMovesToBackground() async throws {
        let device = makeDevice()
        let model = device.launch()
        try await connect(model)
        _ = await model.addManual(draft("run"))
        XCTAssertEqual(try device.cloud.words(), [], "пауза після редагування ще триває")
        await model.movedToBackground()
        XCTAssertEqual(try device.cloud.words(), ["run"])
        XCTAssertTrue(try runner(model).startedNames.contains("VocabSyncBackground"))
        let calls = device.cloud.calls
        await model.movedToBackground()
        XCTAssertEqual(device.cloud.calls, calls, "без змін — без запитів")
    }

    func testChangeIsSentInBackgroundTask() async throws {
        let device = makeDevice()
        let model = device.launch(changeDelay: 0.1)
        try await connect(model)
        let runner = try runner(model)
        _ = await model.addManual(draft("run"))
        await eventually { runner.startedNames.contains("VocabSyncChange") }
        XCTAssertFalse(runner.activeTokens.isEmpty, "пауза теж усередині фонової задачі")
        await eventually { (try? device.cloud.words()) == ["run"] && runner.activeTokens.isEmpty }
    }

    /// Siri: процес працює без сцени, тож `becameActive()` не викликається.
    func testWordAddedWithoutOpeningAppIsSent() async throws {
        let device = makeDevice()
        try await connect(device.launch())
        let container = device.launch(changeDelay: 0.05).container
        await container.ensureLoaded()
        _ = try await container.repository.add(draft("run"))
        await eventually { (try? device.cloud.words()) == ["run"] }
    }

    func testNothingHappensWhenNotConnected() async throws {
        let device = makeDevice()
        let model = device.launch(changeDelay: 0.01)
        await model.becameActive()
        _ = await model.addManual(draft("run"))
        try await Task.sleep(nanoseconds: 100_000_000)
        await model.movedToBackground()
        XCTAssertEqual(device.cloud.calls, [])
        XCTAssertEqual(try runner(model).startedNames.filter { $0.hasPrefix("VocabSync") }, [])
    }

    // MARK: Редактор та імпорт

    /// Переклад надійшов, поки редактор був відкритий; виклики — як у `EntryEditView`.
    func testEditOfEntryTranslatedMeanwhileSurvivesSync() async throws {
        let device = makeDevice()
        let model = device.launch()
        try await connect(model)
        let opened = try await model.container.repository.add(draft("recieve", status: .pending))
        var form = EntryForm(entry: opened)
        var translated = opened
        translated.status = .ready
        translated.translations = ["отримувати"]
        try await model.container.repository.update(translated)
        await model.sync?.syncNow()
        // Файл зберігає час із точністю до секунди.
        try await Task.sleep(nanoseconds: 1_100_000_000)

        form.word = "receive"
        let saved = await model.update(
            form.applied(to: opened), openedFrom: EntryForm(entry: opened).applied(to: opened)
        )
        XCTAssertEqual(saved?.status, .ready)
        await model.sync?.syncNow()
        let entries = await model.container.repository.allEntries()
        XCTAssertEqual(entries.map(\.word), ["receive"])
        XCTAssertEqual(entries.first?.translations, ["отримувати"])
        XCTAssertEqual(try device.cloud.words(), ["receive"])
    }

    func testReplaceImportOverridesDropbox() async throws {
        let device = makeDevice()
        let model = device.launch()
        await model.start()
        for word in ["run", "swim"] { _ = await model.addManual(draft(word)) }
        XCTAssertEqual(model.container.backupCount(), 0)
        try await connect(model)
        XCTAssertEqual(model.container.backupCount(), 1, "копія перед першим об'єднанням")
        // Файл старіший за словник: без `overridingSync` перемогла б версія з Dropbox.
        var imported = try XCTUnwrap(model.entries.first { $0.word == "run" })
        imported.translations = ["імпорт"]
        imported.updatedAt = imported.updatedAt.addingTimeInterval(-5000)
        let url = device.directory.appendingPathComponent("import.json")
        try JSONCoding.makeEncoder().encode(DictionaryFile(entries: [imported])).write(to: url)
        let report = await model.import(from: url, mode: .replace)
        XCTAssertNotNil(report)
        await model.sync?.syncNow()
        let entries = await model.container.repository.allEntries()
        XCTAssertEqual(entries.map(\.translations), [["імпорт"]])
        XCTAssertEqual(try device.cloud.words(), ["run"])
    }
}
