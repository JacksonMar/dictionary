import Foundation
import XCTest
@testable import VocabCore

/// I8b.2–I8b.4 — цикл синхронізації між кількома пристроями через `FakeDropbox`.
final class SyncServiceTests: XCTestCase {
    private var dropbox = FakeDropbox()
    private var devices: [SyncDevice] = []
    private var mac: SyncDevice { devices[0] }
    private var phone: SyncDevice { devices[1] }

    override func setUp() async throws {
        try await super.setUp()
        dropbox = FakeDropbox()
        dropbox.install()
        for _ in 0..<2 { devices.append(try await SyncDevice()) }
    }

    override func tearDown() async throws {
        devices.forEach { $0.fixture.directory.remove() }
        devices = []
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    private func connectBoth() async throws {
        for device in devices { try await device.login() }
    }

    private func syncAll() async {
        for device in devices + devices { await device.service.sync() }
    }

    private func tick() { devices.forEach { $0.clock.advance(by: 60) } }

    private func assertWords(_ expected: [String], line: UInt = #line) async throws {
        for device in devices {
            let words = await device.words()
            XCTAssertEqual(words, expected, line: line)
        }
        XCTAssertEqual(try dropbox.words(), expected, line: line)
    }

    // MARK: Обмін

    func testWordsAndDeletionsReachOtherDevice() async throws {
        try await mac.add("run")
        try await connectBoth()
        try await phone.add("swim")
        await syncAll()
        try await assertWords(["run", "swim"])

        tick()
        try await phone.delete("run")
        await syncAll()
        try await assertWords(["swim"])
        let status = await mac.service.currentStatus
        XCTAssertEqual(status.phase, .idle)
        XCTAssertNil(status.lastError)
        XCTAssertEqual(status.lastSyncedAt, mac.clock.now())
        XCTAssertEqual(mac.settings.lastSyncedAt, mac.clock.now())
    }

    func testNoUploadWithoutChangesEvenIfOrderDiffers() async throws {
        try await mac.add("run")
        try await mac.add("eat")
        try await connectBoth()
        try await phone.add("swim")
        await syncAll()
        // Той самий вміст в іншому порядку.
        let data = try XCTUnwrap(dropbox.file())
        var state = try SyncFile.parse(data)
        state.entries.reverse()
        try dropbox.setFile(state)

        let uploads = dropbox.count("upload")
        for _ in 0..<3 { await syncAll() }
        XCTAssertEqual(dropbox.count("upload"), uploads)
    }

    /// Поля, які файл не розрізняє (порожній `variants`), не мають спричиняти upload у кожному циклі.
    func testNoUploadForDifferenceInvisibleInFile() async throws {
        var entry = TestFixtures.entry(word: "run")
        entry.variants = [:]
        entry.sourceLanguage = ""
        try await mac.repository.replaceAll([entry])
        try await mac.login()
        let uploads = dropbox.count("upload")
        await mac.service.sync()
        await mac.service.sync()
        XCTAssertEqual(dropbox.count("upload"), uploads)
    }

    func testChangesFromDropboxDoNotTriggerSync() async throws {
        try await connectBoth()
        try await mac.add("run")
        await mac.service.syncIfChanged()
        await phone.service.sync()
        let requests = MockURLProtocol.requestCount
        await phone.service.syncIfChanged()
        await mac.service.syncIfChanged()
        XCTAssertEqual(MockURLProtocol.requestCount, requests)

        try await phone.add("swim")
        await phone.service.syncIfChanged()
        XCTAssertEqual(try dropbox.words(), ["run", "swim"])
    }

    func testEmptyDictionaryDoesNotCreateFile() async throws {
        try await mac.login()
        XCTAssertNil(dropbox.file())
        XCTAssertEqual(dropbox.count("upload"), 0)
    }

    // MARK: I8b.2 Конфлікт

    func testConcurrentWriteKeepsBothChanges() async throws {
        try await mac.add("run")
        try await mac.login()
        try await mac.add("swim")
        let existing = try SyncFile.parse(try XCTUnwrap(dropbox.file()))
        let foreign = TestFixtures.entry(word: "fly")
        dropbox.beforeUpload = { [dropbox] in
            try? dropbox.setFile(SyncState(entries: existing.entries + [foreign]))
        }
        let uploads = dropbox.count("upload")
        await mac.service.sync()
        XCTAssertEqual(dropbox.count("upload") - uploads, 2)
        XCTAssertEqual(try dropbox.words(), ["fly", "run", "swim"])
        let words = await mac.words()
        XCTAssertEqual(words, ["fly", "run", "swim"])
    }

    func testFirstUploadDoesNotReplaceFileCreatedMeanwhile() async throws {
        try await mac.add("run")
        dropbox.beforeUpload = { [dropbox] in
            try? dropbox.setFile(SyncState(entries: [TestFixtures.entry(word: "fly")]))
        }
        try await mac.login()
        XCTAssertEqual(try dropbox.words(), ["fly", "run"])
    }

    func testFileDeletedBeforeUploadIsCreatedAgain() async throws {
        try await mac.add("run")
        try await mac.login()
        try await mac.add("swim")
        dropbox.beforeUpload = { [dropbox] in dropbox.removeFile() }
        let status = await mac.service.sync()
        XCTAssertNil(status.lastError)
        XCTAssertEqual(try dropbox.words(), ["run", "swim"])
    }

    func testGivesUpAfterFiveConflicts() async throws {
        try await mac.login()
        try await mac.add("run")
        let conflict = FakeDropbox.json(409, ["error_summary": "path/conflict/file/"])
        dropbox.enqueue("upload", conflict, conflict, conflict, conflict, conflict)
        let status = await mac.service.sync()
        XCTAssertEqual(status.lastError, .conflict)
        XCTAssertEqual(dropbox.count("upload"), 5)
        let next = await mac.service.sync()
        XCTAssertNil(next.lastError)
        XCTAssertEqual(try dropbox.words(), ["run"])
    }

    // MARK: I8b.3 Захист даних

    func testUnreadableRemoteStopsWithoutChanges() async throws {
        try await mac.add("run")
        try await mac.login()
        try await mac.add("swim")
        let valid = try jsonObject(try XCTUnwrap(dropbox.file()))
        func file(_ change: (inout [String: Any]) -> Void) throws -> Data {
            var object = valid
            change(&object)
            return try JSONSerialization.data(withJSONObject: object)
        }
        func entry(_ change: (inout [String: Any]) -> Void) -> [Any] {
            var entry = (valid["entries"] as? [[String: Any]])?.first ?? [:]
            change(&entry)
            return [entry]
        }
        let cases: [(Data, SyncError)] = [
            (Data(), .remoteInvalid),
            (Data("not json".utf8), .remoteInvalid),
            (try XCTUnwrap(dropbox.file()).dropLast(20), .remoteInvalid),
            (try file { $0["schemaVersion"] = 2 }, .remoteNewerSchema(2)),
            (try file { $0["schemaVersion"] = nil }, .remoteInvalid),
            (try file { $0["schemaVersion"] = 0 }, .remoteInvalid),
            (try file { $0["entries"] = nil }, .remoteInvalid),
            (try file { $0["entries"] = entry { $0["updatedAt"] = "yesterday" } }, .remoteInvalid),
            (try file { $0["entries"] = entry { $0["variants"] = ["it": ["status": "ready"]] } }, .remoteInvalid),
            (try file { $0["deletions"] = [["id": "bad"]] }, .remoteInvalid),
            (try file { $0["deletions"] = "bad" }, .remoteInvalid),
        ]
        let local = try mac.fixture.readRaw()
        let uploads = dropbox.count("upload")
        for (index, (data, expected)) in cases.enumerated() {
            dropbox.setFile(data)
            let status = await mac.service.sync()
            XCTAssertEqual(status.lastError, expected, "case \(index)")
            XCTAssertEqual(dropbox.file(), data, "case \(index)")
            XCTAssertEqual(try mac.fixture.readRaw(), local, "case \(index)")
        }
        XCTAssertEqual(dropbox.count("upload"), uploads)
    }

    func testEmptyLocalDictionaryDoesNotEraseRemote() async throws {
        try dropbox.setFile(SyncState(entries: [TestFixtures.entry(word: "run")]))
        try await mac.login()
        let words = await mac.words()
        XCTAssertEqual(words, ["run"])
        XCTAssertEqual(dropbox.count("upload"), 0)
    }

    func testNotLoadedRepositoryIsNotSynced() async throws {
        try dropbox.setFile(SyncState(entries: [TestFixtures.entry(word: "run")]))
        let repository = DictionaryRepository(store: mac.fixture.store, dateProvider: mac.clock)
        let service = SyncService(repository: repository, settings: mac.settings, dateProvider: mac.clock)
        await service.activate(InMemoryRemoteStore())
        let status = await service.sync()
        guard case .localStorage? = status.lastError else { return XCTFail("\(status)") }
    }

    func testLocalSaveFailureKeepsRemote() async throws {
        try await mac.login()
        try dropbox.setFile(SyncState(entries: [TestFixtures.entry(word: "run")]))
        mac.fixture.fileSystem.fail(.writeData)
        let status = await mac.service.sync()
        guard case .localStorage? = status.lastError else { return XCTFail("\(status)") }
        XCTAssertEqual(try dropbox.words(), ["run"])
        XCTAssertEqual(dropbox.count("upload"), 0)
    }

    // MARK: I8b.4 Незавершені записи

    func testPendingIsNotUploadedAndTranslatedWordNeedsNoLookup() async throws {
        try await connectBoth()
        try await mac.add("run", status: .pending)
        try await mac.add("swim", status: .pending)
        await mac.service.sync()
        XCTAssertNil(dropbox.file())

        tick()
        try await phone.add("run")
        await phone.service.sync()
        XCTAssertEqual(try dropbox.words(), ["run"])

        let lookup = StubLookupService([.failure(.offline)])
        let queue = PendingQueueProcessor(
            repository: mac.repository,
            processor: EntryProcessor(
                repository: mac.repository, lookup: lookup,
                registry: LanguagePairRegistry(pairs: [.englishUkrainianSourceOnly]), dateProvider: mac.clock
            ),
            dateProvider: mac.clock
        )
        await mac.service.sync(waitingAtMost: 10)
        await queue.processAll(ignoringBackoff: true)
        XCTAssertEqual(lookup.texts, ["swim"])
        let words = await mac.words()
        XCTAssertEqual(words, ["run", "swim"])
        XCTAssertEqual(try dropbox.words(), ["run"])
    }

    // MARK: Паралельність і очікування

    func testParallelSyncsShareOneCycle() async throws {
        let store = InMemoryRemoteStore()
        let gate = Gate()
        store.gate = gate
        await mac.service.activate(store)
        let service = mac.service
        let tasks = (0..<5).map { _ in Task { await service.sync() } }
        await waitUntil { store.downloads == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        gate.open()
        for task in tasks { _ = await task.value }
        XCTAssertEqual(store.downloads, 1)
    }

    func testChangeDuringCycleIsUploadedByNextCycle() async throws {
        let store = InMemoryRemoteStore()
        let gate = Gate()
        store.uploadGate = gate
        try await mac.add("run")
        await mac.service.activate(store)
        let service = mac.service
        let task = Task { await service.sync() }
        await waitUntil { store.uploads == 1 }
        try await mac.add("swim")
        gate.open()
        _ = await task.value
        XCTAssertEqual(store.uploads, 2)
        XCTAssertEqual(try store.words(), ["run", "swim"])
    }

    func testWaitLimitReturnsWhileSyncContinues() async throws {
        let store = InMemoryRemoteStore()
        let gate = Gate()
        store.gate = gate
        try await mac.add("run")
        await mac.service.activate(store)
        let started = Date()
        await mac.service.sync(waitingAtMost: 0.05)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(store.uploads, 0)
        gate.open()
        let service = mac.service
        await waitUntil { await service.currentStatus.phase == .idle }
        XCTAssertEqual(try store.words(), ["run"])
    }

    func testDisconnectDuringDownloadPreventsMergeAndUpload() async throws {
        let store = InMemoryRemoteStore()
        let gate = Gate()
        store.gate = gate
        store.file = try SyncFile.encode(SyncState(entries: [TestFixtures.entry(word: "fly")]), now: mac.clock.now())
        try await mac.add("run")
        await mac.service.activate(store)
        let service = mac.service
        let task = Task { await service.sync() }
        await waitUntil { store.downloads == 1 }
        await service.deactivate()
        gate.open()
        _ = await task.value
        let words = await mac.words()
        XCTAssertEqual(words, ["run"])
        XCTAssertEqual(store.uploads, 0)
        let status = await service.currentStatus
        XCTAssertEqual(status.phase, .disconnected)
        XCTAssertNil(status.lastError)
    }

    /// Незавершений цикл старого словника не перетинається з новим підключенням.
    func testConnectWaitsForRunningCycle() async throws {
        let old = InMemoryRemoteStore()
        let gate = Gate()
        old.gate = gate
        try await mac.add("run")
        await mac.service.activate(old)
        let service = mac.service
        let cycle = Task { await service.sync() }
        await waitUntil { old.downloads == 1 }
        let new = InMemoryRemoteStore()
        let connection = Task {
            try await service.connect(new, isKnownDictionary: false, choice: nil, beforeSave: {}, didConnect: {})
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(new.downloads, 0)
        gate.open()
        _ = await cycle.value
        let result = try await connection.value
        XCTAssertEqual(result, .connected)
        XCTAssertEqual(try new.words(), ["run"])
    }

    // MARK: Планувальник

    func testSchedulerUploadsOnceAfterChangesStop() async throws {
        let store = InMemoryRemoteStore()
        await mac.service.activate(store)
        await mac.service.sync()
        let scheduler = SyncScheduler(repository: mac.repository, sync: mac.service, changeDelay: 0.2, interval: 60)
        await scheduler.start()
        await scheduler.start()
        for word in ["run", "swim", "fly"] { try await mac.add(word) }
        XCTAssertEqual(store.uploads, 0)
        await waitUntil(timeout: 5) { store.uploads > 0 }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(store.uploads, 1)
        XCTAssertEqual(try store.words(), ["fly", "run", "swim"])
        await scheduler.stop()
        try await mac.add("eat")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(store.uploads, 1)
    }

    func testSchedulerWaitsUntilChangesStop() async throws {
        let store = InMemoryRemoteStore()
        await mac.service.activate(store)
        await mac.service.sync()
        let scheduler = SyncScheduler(repository: mac.repository, sync: mac.service, changeDelay: 0.8, interval: 60)
        await scheduler.start()
        for word in ["run", "swim", "fly", "eat"] {
            try await mac.add(word)
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        await waitUntil(timeout: 5) { store.uploads > 0 }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(store.uploads, 1)
        await scheduler.stop()
    }

    func testSchedulerIgnoresChangesFromDropbox() async throws {
        let store = InMemoryRemoteStore()
        await mac.service.activate(store)
        let scheduler = SyncScheduler(repository: mac.repository, sync: mac.service, changeDelay: 0.1, interval: 60)
        store.file = try SyncFile.encode(SyncState(entries: [TestFixtures.entry(word: "fly")]), now: mac.clock.now())
        await mac.service.sync()
        let downloads = store.downloads
        await scheduler.start()
        store.file = try SyncFile.encode(SyncState(entries: [TestFixtures.entry(word: "eat")]), now: mac.clock.now())
        await mac.service.sync()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(store.downloads, downloads + 1)
        await scheduler.stop()
    }

    func testSchedulerTimerDownloadsForeignChanges() async throws {
        let store = InMemoryRemoteStore()
        await mac.service.activate(store)
        let scheduler = SyncScheduler(repository: mac.repository, sync: mac.service, changeDelay: 60, interval: 0.1)
        await scheduler.start()
        await waitUntil(timeout: 5) { store.downloads > 0 }
        store.file = try SyncFile.encode(SyncState(entries: [TestFixtures.entry(word: "fly")]), now: mac.clock.now())
        let device = mac
        await waitUntil(timeout: 5) { await device.words() == ["fly"] }
        await scheduler.stop()
    }

    // MARK: Запис замінено під час синхронізації

    func testEditorSavesIntoEntryThatReplacedOpenedOne() async throws {
        let opened = try await mac.add("run")
        var foreign = TestFixtures.entry(word: "Run")
        foreign.updatedAt = opened.updatedAt.addingTimeInterval(100)
        try await mac.repository.mergeSynced(SyncState(entries: [foreign]))
        var edited = opened
        edited.word = "run fast"
        edited.translations = ["бігти швидко"]
        do {
            try await mac.repository.update(edited)
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? RepositoryError, .notFound(opened.id))
        }
        let saved = try await mac.repository.update(edited, openedFrom: opened)
        XCTAssertEqual(saved.id, foreign.id)
        let entries = await mac.repository.allEntries()
        XCTAssertEqual(entries.map(\.word), ["run fast"])
        XCTAssertEqual(entries.first?.translations, ["бігти швидко"])

        try await mac.repository.delete(id: foreign.id)
        do {
            try await mac.repository.update(edited, openedFrom: saved)
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? RepositoryError, .notFound(opened.id))
        }
    }

    /// Запис став `ready`, поки редактор був відкритий: правка має пережити наступну синхронізацію.
    func testEditOfEntryTranslatedMeanwhileSurvivesSync() async throws {
        for (changesWord, replacesID) in [(true, false), (false, false), (true, true), (false, true)] {
            let label = "word: \(changesWord), id: \(replacesID)"
            let device = try await SyncDevice()
            devices.append(device)
            dropbox.removeFile()
            try await device.login()
            let opened = try await device.add("recieve", status: .pending)
            device.clock.advance(by: 10)
            var translated = opened
            translated.status = .ready
            translated.translations = ["отримувати"]
            translated.transcription = "/r/"
            if replacesID {
                translated.id = UUID()
                translated.updatedAt = device.clock.now()
                try dropbox.setFile(SyncState(entries: [translated]))
            } else {
                try await device.repository.update(translated)
            }
            await device.service.sync()

            device.clock.advance(by: 10)
            var edited = opened
            if changesWord { edited.word = "receive" } else { edited.translations = ["одержувати"] }
            let saved = try await device.repository.update(edited, openedFrom: opened)
            XCTAssertEqual(saved.status, .ready, label)
            XCTAssertEqual(saved.transcription, "/r/", label)
            await device.service.sync()
            await device.service.sync()

            let local = await device.repository.allEntries()
            let remote = try SyncFile.parse(try XCTUnwrap(dropbox.file())).entries
            for entries in [local, remote] {
                XCTAssertEqual(entries.map(\.word), [changesWord ? "receive" : "recieve"], label)
                XCTAssertEqual(entries.first?.translations, [changesWord ? "отримувати" : "одержувати"], label)
                XCTAssertEqual(entries.first?.status, .ready, label)
            }
        }
    }

    func testEditorKeepsPendingStatusAndReadyTranslations() async throws {
        let pending = try await mac.add("run", status: .pending)
        var edited = pending
        edited.word = "runs"
        var saved = try await mac.repository.update(edited, openedFrom: pending)
        XCTAssertEqual(saved.status, .pending)
        XCTAssertEqual(saved.word, "runs")

        var opened = saved
        opened.translations = ["старий"]
        edited = opened
        edited.translations = []
        var ready = saved
        ready.status = .ready
        ready.translations = ["бігти"]
        try await mac.repository.update(ready)
        saved = try await mac.repository.update(edited, openedFrom: opened)
        XCTAssertEqual(saved.translations, ["бігти"])
    }

    func testWordSyncedDuringLookupIsReportedAsAdded() async throws {
        let gate = Gate()
        let lookup = StubLookupService([.failure(.offline)], gate: gate)
        let processor = PendingQueueProcessor(
            repository: mac.repository,
            processor: EntryProcessor(
                repository: mac.repository, lookup: lookup,
                registry: LanguagePairRegistry(pairs: [.englishUkrainianSourceOnly]), dateProvider: mac.clock
            ),
            dateProvider: mac.clock
        )
        let useCase = AddWordUseCase(
            repository: mac.repository, processor: processor, settings: mac.settings,
            registry: LanguagePairRegistry(pairs: [.englishUkrainianSourceOnly])
        )
        let adding = Task { await useCase.execute(rawText: "run") }
        await waitUntil { lookup.callCount == 1 }
        let foreign = TestFixtures.entry(word: "run")
        try await mac.repository.mergeSynced(SyncState(entries: [foreign]))
        gate.open()
        let outcome = await adding.value
        guard case .added(let entry) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(entry.id, foreign.id)
    }

    // MARK: Помилки мережі

    func testOfflineKeepsWordsAndRecovers() async throws {
        try await mac.login()
        try await mac.add("run")
        dropbox.enqueue("download", ClaudeFixtures.urlError(.notConnectedToInternet))
        var status = await mac.service.sync()
        XCTAssertEqual(status.lastError, .offline)
        status = await mac.service.sync()
        XCTAssertNil(status.lastError)
        XCTAssertEqual(try dropbox.words(), ["run"])
    }

    func testRateLimitPausesRequests() async throws {
        try await mac.login()
        try await mac.add("run")
        dropbox.enqueue("download", FakeDropbox.json(429, [:], headers: ["Retry-After": "20"]))
        await mac.service.sync()
        let requests = MockURLProtocol.requestCount
        mac.clock.advance(by: 19)
        let paused = await mac.service.sync()
        XCTAssertEqual(paused.lastError, .rateLimited(retryAfter: 20))
        XCTAssertEqual(MockURLProtocol.requestCount, requests)
        mac.clock.advance(by: 2)
        let status = await mac.service.sync()
        XCTAssertNil(status.lastError)
        XCTAssertEqual(try dropbox.words(), ["run"])
    }

    func testRevokedAccessAsksToSignIn() async throws {
        try await mac.add("run")
        try await mac.login()
        dropbox.revokeAccess()
        let status = await mac.service.sync()
        XCTAssertEqual(status.lastError, .signInRequired)
        let words = await mac.words()
        XCTAssertEqual(words, ["run"])
    }

    func testStatusStream() async throws {
        var iterator = await mac.service.statusUpdates().makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first?.phase, .disconnected)
        try await mac.login()
        let next = await iterator.next()
        XCTAssertEqual(next?.phase, .idle)
    }
}

/// Спільний файл без HTTP: шлюзи дають змогу зупинити цикл у потрібний момент.
private final class InMemoryRemoteStore: RemoteDictionaryStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedFile: Data?
    private var revision = 0
    private var downloadCount = 0
    private var uploadCount = 0
    var gate: Gate?
    var uploadGate: Gate?

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    var file: Data? {
        get { locked { storedFile } }
        set { locked { storedFile = newValue; revision += 1 } }
    }
    var downloads: Int { locked { downloadCount } }
    var uploads: Int { locked { uploadCount } }

    func words() throws -> [String] {
        try SyncFile.parse(try XCTUnwrap(file)).entries.map(\.word).sorted()
    }

    func download() async throws -> RemoteDictionaryFile? {
        locked { downloadCount += 1 }
        await gate?.wait()
        return locked { storedFile.map { RemoteDictionaryFile(data: $0, revision: String(revision)) } }
    }

    func upload(_ data: Data, replacing expected: String?) async throws {
        locked { uploadCount += 1 }
        await uploadGate?.wait()
        try locked {
            guard (storedFile == nil ? nil : String(revision)) == expected else { throw SyncError.conflict }
            storedFile = data
            revision += 1
        }
    }
}
