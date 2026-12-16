import Foundation
import XCTest
@testable import VocabCore

/// I8a.1, I8a.2, I8a.4 — формат, позначки видалення в репозиторії, імпорт. Два «пристрої» зі своїми сховищами.
final class SyncDeletionTests: XCTestCase {
    private struct Device {
        let fixture: StoreFixture
        let repository: DictionaryRepository
        let transfer: DictionaryTransferService
    }

    private var devices: [Device] = []
    private var mac: Device { devices[0] }
    private var phone: Device { devices[1] }

    override func setUp() async throws {
        try await super.setUp()
        for _ in 0..<2 {
            let fixture = try StoreFixture()
            let repository = DictionaryRepository(store: fixture.store, dateProvider: fixture.dateProvider)
            _ = try await repository.load()
            let backups = BackupManager(
                directory: fixture.directory.paths.backupsDirectory,
                fileSystem: fixture.fileSystem, dateProvider: fixture.dateProvider
            )
            let transfer = DictionaryTransferService(
                repository: repository, store: fixture.store, backups: backups, dateProvider: fixture.dateProvider
            )
            devices.append(Device(fixture: fixture, repository: repository, transfer: transfer))
        }
    }

    override func tearDown() async throws {
        devices.forEach { $0.fixture.directory.remove() }
        devices = []
        try await super.tearDown()
    }

    private func tick(_ seconds: TimeInterval = 60) {
        devices.forEach { $0.fixture.dateProvider.advance(by: seconds) }
    }

    /// Обидва напрямки: після виклику стан пристроїв однаковий.
    private func sync() async throws {
        let merged = try await phone.repository.mergeSynced(try await mac.repository.syncState())
        try await mac.repository.mergeSynced(merged)
    }

    private func words(_ device: Device) async -> [String] {
        await device.repository.allEntries().map(\.word).sorted()
    }

    private func assertWords(_ expected: [String], line: UInt = #line) async {
        for device in devices {
            let actual = await words(device)
            XCTAssertEqual(actual, expected, line: line)
        }
    }

    private func importFile(_ entries: [Entry]) throws -> URL {
        let url = mac.fixture.directory.url.appendingPathComponent("import.json")
        try DictionaryExporter.exportData(entries: entries, now: TestDates.reference).write(to: url)
        return url
    }

    // MARK: - Формат

    func testFileWithoutDeletionsHasNoNewKeys() async throws {
        _ = try await mac.repository.add(TestFixtures.draft(word: "run"))
        let text = String(decoding: try mac.fixture.readRaw(), as: UTF8.self)
        XCTAssertFalse(text.contains("deletions"))
        XCTAssertFalse(text.contains("refreshedAt"))
    }

    func testDeletionsSurviveReload() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "Run"))
        tick()
        try await mac.repository.delete(id: run.id)

        let reloaded = DictionaryRepository(store: mac.fixture.store, dateProvider: mac.fixture.dateProvider)
        _ = try await reloaded.load()
        let state = try await reloaded.syncState()
        XCTAssertEqual(state, SyncState(deletions: [
            EntryDeletion(id: run.id, languagePair: "en-uk", key: "run", deletedAt: TestDates.reference.addingTimeInterval(60)),
        ]))
        // Подальші зміни не гублять позначку.
        _ = try await reloaded.add(TestFixtures.draft(word: "walk"))
        XCTAssertEqual(try mac.fixture.store.load().file.deletions, state.deletions)
    }

    func testMalformedDeletionsDoNotCorruptDictionary() throws {
        for deletions in [#""oops""#, #"[{"id":"bad"}, 5]"#, "null"] {
            try mac.fixture.writeRaw(#"{"schemaVersion":1,"entries":[],"deletions":\#(deletions)}"#)
            let result = try mac.fixture.store.load()
            XCTAssertNil(result.recoveredBackupURL)
            XCTAssertEqual(result.file.deletions, [])
        }
    }

    func testFailedSaveKeepsEntryAndAddsNoDeletion() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        let before = try await mac.repository.syncState()
        mac.fixture.fileSystem.fail(.replaceItem)
        do {
            try await mac.repository.delete(id: run.id)
            XCTFail("delete must fail")
        } catch {}
        let after = try await mac.repository.syncState()
        XCTAssertEqual(after, before)
    }

    // MARK: - Видалення між пристроями

    func testDeletedWordDoesNotReturn() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        _ = try await phone.repository.add(TestFixtures.draft(word: "walk"))
        try await sync()
        await assertWords(["run", "walk"])

        tick()
        try await mac.repository.delete(id: run.id)
        try await sync()
        await assertWords(["walk"])
        try await sync()
        await assertWords(["walk"])
    }

    func testLaterEditOnOtherDeviceBeatsDeletion() async throws {
        var run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        try await sync()
        tick()
        try await mac.repository.delete(id: run.id)
        tick()
        run.translations = ["нове"]
        _ = try await phone.repository.update(run)
        try await sync()
        await assertWords(["run"])
    }

    func testWordReaddedInSameSecondSurvivesSync() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        try await sync()
        try await mac.repository.delete(id: run.id)
        let again = try await mac.repository.add(TestFixtures.draft(word: "run"))
        XCTAssertNotEqual(again.id, run.id)
        try await sync()
        await assertWords(["run"])
        let stored = await phone.repository.entry(id: again.id)
        XCTAssertEqual(stored, again)
    }

    func testRenameToDeletedWordSurvivesSync() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        var walk = try await mac.repository.add(TestFixtures.draft(word: "walk"))
        try await mac.repository.delete(id: run.id)
        walk.word = "run"
        _ = try await mac.repository.update(walk)
        try await sync()
        await assertWords(["run"])
    }

    func testDeletingPendingEntryLeavesNoDeletion() async throws {
        _ = try await mac.repository.add(TestFixtures.draft(word: "run"))
        tick()
        var draft = TestFixtures.draft(word: "run")
        draft.status = .pending
        let pending = try await phone.repository.add(draft)
        try await phone.repository.delete(id: pending.id)
        let state = try await phone.repository.syncState()
        XCTAssertEqual(state.deletions, [])
        try await sync()
        await assertWords(["run"])
    }

    func testDeletingOneOfTwoEqualWordsKeepsTheOther() async throws {
        let first = TestFixtures.entry(word: "run")
        let second = TestFixtures.entry(word: "Run")
        try await mac.repository.replaceAll([first, second])
        tick()
        try await mac.repository.delete(id: first.id)
        try await sync()
        await assertWords(["Run"])
    }

    func testReimportOfEntryWithFractionalDateSurvivesSync() async throws {
        let date = TestDates.reference.addingTimeInterval(500.7)
        let entry = TestFixtures.entry(word: "run", date: date)
        _ = try await mac.repository.mergeImported([entry])
        try await mac.repository.delete(id: entry.id)
        _ = try await mac.repository.mergeImported([entry])
        try await sync()
        await assertWords(["run"])
    }

    func testReplaceDoesNotDeleteInvalidFileEntriesElsewhere() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        let walk = try await mac.repository.add(TestFixtures.draft(word: "walk"))
        try await sync()
        tick()
        var broken = try M4.rawEntry(run)
        broken["status"] = "unknown"
        let url = mac.fixture.directory.url.appendingPathComponent("import.json")
        try M4.rawFileData([broken, M4.rawEntry(walk)]).write(to: url)
        _ = try await mac.transfer.importDictionary(from: url, mode: .replace, overridingSync: true)
        try await sync()
        await assertWords(["run", "walk"])
    }

    func testMergeWithoutChangesDoesNotWrite() async throws {
        _ = try await mac.repository.add(TestFixtures.draft(word: "run"))
        try await sync()
        let before = try mac.fixture.readRaw()
        tick()
        try await mac.repository.mergeSynced(try await phone.repository.syncState())
        XCTAssertEqual(try mac.fixture.readRaw(), before, "exportedAt would change on write")
    }

    func testSyncBeforeLoadThrows() async throws {
        let fresh = DictionaryRepository(store: mac.fixture.store, dateProvider: mac.fixture.dateProvider)
        do {
            try await fresh.mergeSynced(SyncState())
            XCTFail("expected notLoaded")
        } catch {
            XCTAssertEqual(error as? RepositoryError, .notLoaded)
        }
    }

    // MARK: - Імпорт

    func testMergeImportRestoresDeletedWordEverywhere() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        let url = try importFile([run])
        try await sync()
        tick()
        try await mac.repository.delete(id: run.id)
        try await sync()
        tick()
        let report = try await mac.transfer.importDictionary(from: url, mode: .merge)
        XCTAssertEqual(report.added, 1)
        try await sync()
        await assertWords(["run"])
    }

    func testReplaceSpreadsToOtherDevice() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        _ = try await mac.repository.add(TestFixtures.draft(word: "walk"))
        var old = run
        old.translations = ["з файлу"]
        let url = try importFile([old, TestFixtures.entry(word: "swim")])
        tick()
        _ = try await mac.repository.update(run)
        try await sync()
        tick()

        _ = try await mac.transfer.importDictionary(from: url, mode: .replace, overridingSync: true)
        try await sync()

        await assertWords(["run", "swim"])
        let onPhone = await phone.repository.entry(id: run.id)
        XCTAssertEqual(onPhone?.translations, ["з файлу"], "older file version must beat the newer synced one")
    }

    func testReplaceKeepsUnchangedEntriesUntouched() async throws {
        let run = try await mac.repository.add(TestFixtures.draft(word: "run"))
        let url = try importFile([run])
        tick()
        _ = try await mac.transfer.importDictionary(from: url, mode: .replace, overridingSync: true)
        let entries = await mac.repository.allEntries()
        XCTAssertEqual(entries, [run])
    }
}
