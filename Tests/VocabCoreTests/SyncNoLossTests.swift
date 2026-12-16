import Foundation
import XCTest
@testable import VocabCore

/// I8a.3 — синхронізація не губить слів: справжні репозиторії, дії користувача між синхронізаціями.
final class SyncNoLossTests: XCTestCase {
    private final class MemoryStore: DictionaryStoring, @unchecked Sendable {
        let fileURL = URL(fileURLWithPath: "/dev/null/dictionary.json")
        private let lock = NSLock()
        private var file = DictionaryFile.empty

        func load() throws -> LoadResult {
            lock.lock(); defer { lock.unlock() }
            return LoadResult(file: file)
        }

        func save(_ file: DictionaryFile) throws {
            lock.lock(); defer { lock.unlock() }
            self.file = file
        }
    }

    /// Кілька пристроїв і спільний файл; один годинник.
    private final class World {
        let clock = FixedDateProvider(TestDates.reference)
        var devices: [DictionaryRepository] = []
        var remote = SyncState()

        init(devices count: Int) async throws {
            for _ in 0..<count {
                let repository = DictionaryRepository(store: MemoryStore(), dateProvider: clock)
                _ = try await repository.load()
                devices.append(repository)
            }
        }

        func sync(_ device: Int) async throws {
            remote = try await devices[device].mergeSynced(remote)
        }

        func add(_ word: String, on device: Int) async throws -> Entry {
            clock.advance(by: 1)
            return try await devices[device].add(TestFixtures.draft(word: word))
        }

        @discardableResult
        func rename(_ entry: Entry, to word: String, on device: Int) async throws -> Entry {
            clock.advance(by: 1)
            var edited = entry
            edited.word = word
            return try await devices[device].update(edited)
        }

        func words(_ device: Int) async -> [String] {
            await devices[device].allEntries().map(\.word).sorted()
        }

        func settle(_ order: [Int]) async throws {
            for _ in 0..<2 { for device in order { try await sync(device) } }
        }
    }

    func testRenameSurvivesWhenOldWordWasEditedElsewhere() async throws {
        let world = try await World(devices: 2)
        let macRun = try await world.add("run", on: 0)
        let phoneRun = try await world.add("run", on: 1)
        try await world.sync(1)
        try await world.rename(phoneRun, to: "swim", on: 1)
        try await world.rename(macRun, to: "run", on: 0) // редагування без зміни слова
        try await world.settle([0, 1])
        for device in 0..<2 {
            let words = await world.words(device)
            XCTAssertEqual(words, ["run", "swim"])
        }
    }

    func testRenameSurvivesWhenOldWordWasAddedElsewhere() async throws {
        for order in [[1, 0], [0, 1]] {
            let world = try await World(devices: 2)
            let swim = try await world.add("swim", on: 0)
            try await world.sync(0)
            try await world.rename(swim, to: "walk", on: 0)
            _ = try await world.add("swim", on: 1)
            try await world.settle(order)
            for device in 0..<2 {
                let words = await world.words(device)
                XCTAssertEqual(words, ["swim", "walk"], "order \(order)")
            }
        }
    }

    // MARK: - Випадкові дії

    private struct Event {
        let record: UUID
        /// `true` — після дії слово є; `false` — його видалено або перейменовано.
        let present: Bool
        let isDeletion: Bool
        let time: Int
    }

    /// Слово мусить бути в словнику, якщо остання дія з ним його створила чи змінила і після неї той самий запис
    /// ніде не змінювали. Слово мусить зникнути, якщо остання дія з ним — видалення.
    /// Тест свідомо не перевіряє слово, чий останній запис потім змінили на іншому пристрої: зокрема відому
    /// рідкісну втрату з SYNC_PLAN §7.
    func testRandomActionsNeverLoseOrResurrectWords() async throws {
        let vocabulary = ["run", "walk", "swim", "fly", "jump"]
        var rng = SeededGenerator(state: 2026)
        var checkedPresent = 0
        var checkedDeleted = 0

        for round in 0..<1_500 {
            let world = try await World(devices: 3)
            var lastByWord: [String: Event] = [:]
            var lastByRecord: [UUID: Int] = [:]
            var history: [String] = []

            func note(_ word: String, _ record: UUID, present: Bool, deletion: Bool = false, time: Int) {
                lastByWord[word] = Event(record: record, present: present, isDeletion: deletion, time: time)
                lastByRecord[record] = time
            }

            for time in 0..<Int.random(in: 4...18, using: &rng) {
                let device = Int.random(in: 0..<3, using: &rng)
                let repository = world.devices[device]
                let entries = await repository.allEntries()
                let word = vocabulary.randomElement(using: &rng)!
                let isFree = !entries.contains { $0.word == word }
                switch Int.random(in: 0..<10, using: &rng) {
                case 0..<3:
                    guard isFree else { continue }
                    let entry = try await world.add(word, on: device)
                    note(word, entry.id, present: true, time: time)
                    history.append("\(device): add \(word)")
                case 3..<5:
                    guard isFree, let entry = entries.randomElement(using: &rng) else { continue }
                    try await world.rename(entry, to: word, on: device)
                    note(entry.word, entry.id, present: false, time: time)
                    note(word, entry.id, present: true, time: time)
                    history.append("\(device): \(entry.word) -> \(word)")
                case 5:
                    guard let entry = entries.randomElement(using: &rng) else { continue }
                    try await world.rename(entry, to: entry.word, on: device)
                    note(entry.word, entry.id, present: true, time: time)
                    history.append("\(device): edit \(entry.word)")
                case 6:
                    guard let entry = entries.randomElement(using: &rng) else { continue }
                    world.clock.advance(by: 1)
                    try await repository.delete(id: entry.id)
                    note(entry.word, entry.id, present: false, deletion: true, time: time)
                    history.append("\(device): delete \(entry.word)")
                default:
                    try await world.sync(device)
                    history.append("\(device): sync")
                }
            }

            try await world.settle([0, 1, 2].shuffled(using: &rng))
            let words = await world.words(0)
            for device in 1..<3 {
                let other = await world.words(device)
                XCTAssertEqual(other, words, "diverged, round \(round)")
            }
            for (word, event) in lastByWord {
                if event.present, lastByRecord[event.record] == event.time {
                    checkedPresent += 1
                    guard words.contains(word) else {
                        return XCTFail("lost \(word), round \(round): \(history)")
                    }
                } else if event.isDeletion {
                    checkedDeleted += 1
                    guard !words.contains(word) else {
                        return XCTFail("resurrected \(word), round \(round): \(history)")
                    }
                }
            }
        }
        XCTAssertGreaterThan(checkedPresent, 1_000)
        XCTAssertGreaterThan(checkedDeleted, 300)
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
