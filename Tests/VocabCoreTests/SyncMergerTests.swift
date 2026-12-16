import Foundation
import XCTest
@testable import VocabCore

/// I8a.3 — `SyncMerger`: правила, симетричність, збіжність кількох пристроїв.
final class SyncMergerTests: XCTestCase {
    private func at(_ seconds: TimeInterval) -> Date { TestDates.reference.addingTimeInterval(seconds) }

    private func uuid(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
    }

    private func entry(
        _ id: Int, _ word: String, created: TimeInterval = 0, updated: TimeInterval,
        status: EntryStatus = .ready, translations: [String] = ["а"], variants: [String: EntryVariant]? = nil
    ) -> Entry {
        Entry(id: uuid(id), languagePair: "en-uk", word: word, translations: translations, status: status,
              createdAt: at(created), updatedAt: at(updated), variants: variants)
    }

    private func variant(_ word: String, key: String, status: EntryStatus = .ready, refreshed: TimeInterval? = nil) -> EntryVariant {
        EntryVariant(word: word, translations: ["а"], status: status, sourceKey: key, refreshedAt: refreshed.map(at))
    }

    private func deletion(_ id: Int, _ key: String, _ time: TimeInterval) -> EntryDeletion {
        EntryDeletion(id: uuid(id), languagePair: "en-uk", key: key, deletedAt: at(time))
    }

    private func sorted(_ state: SyncState) -> SyncState {
        SyncState(entries: state.entries.sorted { $0.id.uuidString < $1.id.uuidString }, deletions: state.deletions)
    }

    /// Результат однаковий в обох напрямках.
    private func merge(_ a: SyncState, _ b: SyncState, line: UInt = #line) -> SyncState {
        let result = sorted(SyncMerger.merge(a, b))
        XCTAssertEqual(result, sorted(SyncMerger.merge(b, a)), "merge must be symmetric", line: line)
        return result
    }

    // MARK: - Правила

    func testDifferentWordsAreAllKept() {
        let result = merge(SyncState(entries: [entry(1, "run", updated: 0)]), SyncState(entries: [entry(2, "walk", updated: 0)]))
        XCTAssertEqual(result.entries.map(\.word), ["run", "walk"])
    }

    func testLaterUpdateWins() {
        let old = entry(1, "run", updated: 1, translations: ["старе"])
        let new = entry(1, "run", updated: 2, translations: ["нове"])
        XCTAssertEqual(merge(SyncState(entries: [old]), SyncState(entries: [new])).entries, [new])
    }

    func testReadyBeatsNewerPending() {
        let ready = entry(1, "run", updated: 1)
        let pending = entry(2, "Run", created: -5, updated: 9, status: .pending, translations: [])
        XCTAssertEqual(merge(SyncState(entries: [ready]), SyncState(entries: [pending])).entries, [ready],
                       "pending entry contributes neither content nor id")
    }

    func testSameWordKeepsIDOfWinnerAndEarliestCreationDate() {
        let first = entry(7, "run", created: 0, updated: 1, translations: ["старе"])
        let second = entry(2, "run", created: 5, updated: 9, translations: ["нове"])
        let result = merge(SyncState(entries: [first]), SyncState(entries: [second])).entries
        XCTAssertEqual(result.map(\.id), [uuid(2)])
        XCTAssertEqual(result.first?.translations, ["нове"])
        XCTAssertEqual(result.first?.createdAt, at(0))
    }

    func testRenamedEntryAndReaddedOldWordAreBothKept() {
        let stale = SyncState(entries: [entry(1, "run", updated: 1)])
        let current = SyncState(entries: [entry(1, "running", updated: 5), entry(2, "run", created: 6, updated: 6)])
        XCTAssertEqual(merge(stale, current), current)
    }

    func testSameTimeDifferentContentIsDeterministic() {
        let a = entry(1, "run", updated: 1, translations: ["а"])
        let b = entry(1, "run", updated: 1, translations: ["б"])
        XCTAssertEqual(merge(SyncState(entries: [a]), SyncState(entries: [b])).entries.count, 1)
    }

    func testFractionalDatesDoNotCauseEndlessDifference() {
        let local = SyncState(entries: [entry(1, "run", updated: 1.7)])
        let onDisk = SyncState(entries: [entry(1, "run", updated: 1)])
        XCTAssertEqual(merge(local, onDisk), onDisk)
    }

    func testRenameToWordExistingElsewhereDoesNotBringOldWordBack() {
        let before = SyncState(entries: [entry(1, "run", created: 1, updated: 1)])
        let renamed = SyncState(entries: [entry(1, "swim", created: 1, updated: 9)])
        let other = SyncState(entries: [entry(2, "swim", created: 0, updated: 2)])
        let merged = merge(renamed, other)
        XCTAssertEqual(merged.entries.map(\.word), ["swim"])
        XCTAssertEqual(merged.deletions, [EntryDeletion(id: uuid(2), languagePair: "en-uk", key: nil, deletedAt: at(2))])
        XCTAssertEqual(merge(before, merged), merged)

        // Те саме, коли перемагає інший запис: перейменований `id` поглинуто, його стара копія не повертається.
        let newer = merge(renamed, SyncState(entries: [entry(2, "swim", updated: 12)]))
        XCTAssertEqual(newer.entries.map(\.id), [uuid(2)])
        XCTAssertEqual(merge(before, newer), newer)
    }

    // MARK: - Варіанти

    func testReadyVariantFromOlderEntryIsKept() {
        let old = entry(1, "run", updated: 1, variants: ["it": variant("correre", key: "run")])
        let new = entry(1, "run", updated: 2, variants: ["it": variant("", key: "run", status: .pending)])
        XCTAssertEqual(merge(SyncState(entries: [old]), SyncState(entries: [new])).entries.first?.variants?["it"]?.word, "correre")
    }

    func testRefreshedVariantWinsOverNewerEntryEdit() {
        let refreshed = entry(1, "run", updated: 1, variants: ["it": variant("nuovo", key: "run", refreshed: 3)])
        let edited = entry(1, "run", updated: 2, variants: ["it": variant("vecchio", key: "run")])
        XCTAssertEqual(merge(SyncState(entries: [refreshed]), SyncState(entries: [edited])).entries.first?.variants?["it"]?.word, "nuovo")
    }

    func testStaleVariantIsDroppedAfterRename() {
        let old = entry(1, "run", updated: 1, variants: ["it": variant("correre", key: "run")])
        let renamed = entry(1, "walk", updated: 2)
        XCTAssertNil(merge(SyncState(entries: [old]), SyncState(entries: [renamed])).entries.first?.variants)
    }

    func testUserSelectedVariantIsKeptEvenWithOtherSourceKey() {
        var a = entry(1, "run", updated: 2, variants: ["it": variant("corsa", key: "other")])
        a.sourceLanguage = "it"
        let b = entry(1, "run", updated: 1, variants: ["it": variant("correre", key: "run", refreshed: 9)])
        XCTAssertEqual(merge(SyncState(entries: [a]), SyncState(entries: [b])).entries.first?.variants?["it"]?.word, "corsa")
    }

    // MARK: - Видалення

    func testDeletionRemovesOlderEntryByIDAndByWord() {
        let deleted = SyncState(deletions: [deletion(1, "run", 5)])
        XCTAssertEqual(merge(SyncState(entries: [entry(1, "renamed", updated: 4)]), deleted), deleted)
        XCTAssertEqual(merge(SyncState(entries: [entry(2, "run", updated: 4)]), deleted), deleted)
        XCTAssertEqual(merge(SyncState(entries: [entry(1, "run", updated: 5)]), deleted), deleted, "equal time: deletion wins")
    }

    func testNewerEditBeatsDeletion() {
        let edited = entry(1, "run", updated: 6)
        let result = merge(SyncState(entries: [edited]), SyncState(deletions: [deletion(1, "run", 5)]))
        XCTAssertEqual(result.entries, [edited])
        XCTAssertEqual(result.deletions.count, 1)
    }

    func testDeletionOfOtherPairDoesNotApply() {
        var italian = entry(2, "run", updated: 1)
        italian.languagePair = "it-uk"
        XCTAssertEqual(merge(SyncState(entries: [italian]), SyncState(deletions: [deletion(1, "run", 5)])).entries, [italian])
    }

    func testLatestDeletionOfSameWordIsKept() {
        let result = merge(SyncState(deletions: [deletion(1, "run", 5)]), SyncState(deletions: [deletion(1, "run", 8)]))
        XCTAssertEqual(result.deletions, [deletion(1, "run", 8)])
    }

    // MARK: - Властивості на згенерованих станах

    /// Коректний локальний стан: унікальні `id` і слова, позначки не накривають живі записи. Малі діапазони —
    /// щоб збіги `id`, слів і часу траплялися постійно.
    private func randomState(_ rng: inout SeededGenerator, readyOnly: Bool = false) -> SyncState {
        let words = ["run", "walk", "swim", "fly"]
        var entries: [Entry] = []
        for id in 1...5 where Bool.random(using: &rng) {
            let word = words.randomElement(using: &rng)!
            if entries.contains(where: { $0.word == word }) { continue }
            let status: EntryStatus = readyOnly || Int.random(in: 0..<4, using: &rng) > 0 ? .ready : .pending
            let created = TimeInterval(Int.random(in: 0..<3, using: &rng))
            var variants: [String: EntryVariant]?
            if Bool.random(using: &rng) {
                variants = ["it": variant(
                    ["x", "y"].randomElement(using: &rng)!,
                    key: words.randomElement(using: &rng)!,
                    status: Bool.random(using: &rng) ? .ready : .pending,
                    refreshed: Bool.random(using: &rng) ? TimeInterval(Int.random(in: 0..<4, using: &rng)) : nil
                )]
            }
            // Незавершений запис існує лише на своєму пристрої (DS8), тож його `id` ніде не повторюється.
            let entryID = status == .ready ? id : Int.random(in: 100..<1_000_000, using: &rng)
            var item = entry(entryID, word, created: created, updated: created + TimeInterval(Int.random(in: 0..<4, using: &rng)),
                             status: status, translations: [["а", "б"].randomElement(using: &rng)!], variants: variants)
            item.sourceLanguage = Int.random(in: 0..<4, using: &rng) == 0 ? "it" : nil
            entries.append(item)
        }
        let deletions = (0..<Int.random(in: 0..<3, using: &rng)).map { _ in
            deletion(Int.random(in: 1...5, using: &rng), words.randomElement(using: &rng)!, TimeInterval(Int.random(in: 0..<6, using: &rng)))
        }
        let index = DeletionIndex(deletions)
        return SyncState(entries: entries.filter { !index.covers($0) }, deletions: SyncMerger.mergeDeletions(deletions, []))
    }

    func testMergeIsSymmetricIdempotentAndAbsorbing() {
        var rng = SeededGenerator(state: 8)
        for round in 0..<20_000 {
            let a = randomState(&rng)
            let b = randomState(&rng)
            let merged = sorted(SyncMerger.merge(a, b))
            guard merged == sorted(SyncMerger.merge(b, a)) else { return XCTFail("not symmetric, round \(round)") }
            guard sorted(SyncMerger.merge(a, a)) == sorted(a) else { return XCTFail("not idempotent, round \(round)") }
            // Повторна синхронізація нічого не змінює — інакше пристрої відправляли б файл нескінченно.
            guard sorted(SyncMerger.merge(a, merged)) == merged, sorted(SyncMerger.merge(b, merged)) == merged else {
                return XCTFail("not absorbing, round \(round)\na=\(a)\nb=\(b)\nm=\(merged)")
            }
            XCTAssertEqual(Set(merged.entries.map(\.id)).count, merged.entries.count)
            XCTAssertEqual(Set(merged.entries.map(WordIdentity.init)).count, merged.entries.count)
        }
    }

    func testThreeDevicesConvergeInAnyOrder() {
        var rng = SeededGenerator(state: 42)
        for round in 0..<5_000 {
            var devices = (0..<3).map { _ in randomState(&rng, readyOnly: true) }
            var remote = SyncState()
            func sync(_ device: Int) {
                remote = SyncMerger.merge(devices[device], remote)
                devices[device] = remote
            }
            for _ in 0..<6 { sync(Int.random(in: 0..<3, using: &rng)) }
            // Кожен пристрій синхронізувався двічі після останньої зміни.
            for device in [0, 1, 2, 0, 1, 2] { sync(device) }
            let expected = sorted(remote)
            guard devices.allSatisfy({ sorted($0) == expected }) else { return XCTFail("diverged, round \(round)") }
        }
    }
}
