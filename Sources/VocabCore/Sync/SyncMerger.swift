import Foundation

/// Стан словника, яким обмінюються пристрої (I8).
public struct SyncState: Equatable, Sendable {
    public var entries: [Entry]
    public var deletions: [EntryDeletion]

    public init(entries: [Entry] = [], deletions: [EntryDeletion] = []) {
        self.entries = entries
        self.deletions = deletions
    }
}

/// Ідентичність слова: (`languagePair`, `TextNormalizer.key(word)`).
struct WordIdentity: Hashable {
    let languagePair: String
    let key: String

    init(_ entry: Entry) {
        languagePair = entry.languagePair
        key = TextNormalizer.key(entry.word)
    }

    init(languagePair: String, word: String) {
        self.languagePair = languagePair
        key = TextNormalizer.key(word)
    }
}

/// Симетричне об'єднання двох станів (SYNC_PLAN §2). На відміну від `ImportMerger`, не надає переваги локальному
/// боку: результат (з точністю до порядку записів) не залежить від порядку аргументів, тож пристрої сходяться до
/// одного стану. Порядок записів — як у першому аргументі, нові — в кінці.
///
/// Кроки: позначки видалення → згортання за `id` → згортання за словом. Саме в такому порядку: якщо `id1`
/// перейменовано, а його старе слово додано знову як `id2`, обидва записи лишаються.
public enum SyncMerger {
    public static func merge(_ lhs: SyncState, _ rhs: SyncState) -> SyncState {
        let deletions = mergeDeletions(lhs.deletions, rhs.deletions)
        let index = DeletionIndex(deletions)
        let alive = (lhs.entries + rhs.entries)
            .map(roundingDates)
            .filter { !index.covers($0) }
        let byID = collapse(alive, by: \.id).map(\.entry)
        let byWord = collapse(byID, by: WordIdentity.init)
        return SyncState(
            entries: byWord.map(\.entry),
            deletions: mergeDeletions(deletions, byWord.flatMap(\.absorbed))
        )
    }

    /// Об'єднання множин; для того самого запису й слова лишається найпізніша позначка. Порядок сталий.
    static func mergeDeletions(_ lhs: [EntryDeletion], _ rhs: [EntryDeletion]) -> [EntryDeletion] {
        struct Identity: Hashable {
            let id: UUID
            let languagePair: String
            let key: String?
        }
        var latest: [Identity: EntryDeletion] = [:]
        for deletion in lhs + rhs {
            var rounded = deletion
            rounded.deletedAt = deletion.deletedAt.roundedDownToSecond
            let identity = Identity(id: deletion.id, languagePair: deletion.languagePair, key: deletion.key)
            if let existing = latest[identity], existing.deletedAt >= rounded.deletedAt { continue }
            latest[identity] = rounded
        }
        return latest.values.sorted { lhs, rhs in
            if lhs.deletedAt != rhs.deletedAt { return lhs.deletedAt < rhs.deletedAt }
            if lhs.id != rhs.id { return lhs.id.uuidString < rhs.id.uuidString }
            return (lhs.languagePair, lhs.key ?? "") < (rhs.languagePair, rhs.key ?? "")
        }
    }

    // MARK: - Згортання

    private struct Collapsed {
        let entry: Entry
        /// Позначки для `id`, які поглинув `entry`. Без них старіша копія поглинутого запису (напр. під словом,
        /// яке він мав до перейменування) повернулася б з іншого пристрою.
        var absorbed: [EntryDeletion] = []
    }

    private static func collapse<Key: Hashable>(_ entries: [Entry], by key: (Entry) -> Key) -> [Collapsed] {
        var order: [Key] = []
        var groups: [Key: [Entry]] = [:]
        for entry in entries {
            let groupKey = key(entry)
            if groups[groupKey] == nil { order.append(groupKey) }
            groups[groupKey, default: []].append(entry)
        }
        return order.compactMap { groups[$0].flatMap(combine) }
    }

    /// Одна версія з кількох версій того самого запису чи слова.
    private static func combine(_ group: [Entry]) -> Collapsed? {
        guard let first = group.first else { return nil }
        if group.allSatisfy({ $0 == first }) { return Collapsed(entry: first) }

        let winner = group.dropFirst().reduce(first) { precedes($0, $1) ? $1 : $0 }
        // Незавершені записи не залишають свого пристрою, тож на ready-переможця вони не впливають.
        let contributors = group.filter { $0.status == .ready || winner.status != .ready }

        // `id` лишається від переможця. Чужий `id` з новішим часом перекрив би перейменування, яке інший пристрій
        // зробив із тим записом.
        var result = winner
        result.createdAt = contributors.map(\.createdAt).min() ?? winner.createdAt
        result.variants = combineVariants(contributors, winner: winner)
        // Час позначки — час самого поглинутого запису: пізніша зміна цього запису на іншому пристрої має лишитися.
        let absorbed = group
            .filter { $0.status == .ready && $0.id != winner.id }
            .map { EntryDeletion(id: $0.id, languagePair: $0.languagePair, key: nil, deletedAt: $0.updatedAt) }
        return Collapsed(entry: result, absorbed: absorbed)
    }

    /// Повний порядок версій: `ready` > незавершений; далі пізніший `updatedAt`; далі — вміст; далі — менший `id`.
    private static func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
        let lhsReady = lhs.status == .ready
        let rhsReady = rhs.status == .ready
        if lhsReady != rhsReady { return rhsReady }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
        let lhsContent = content(lhs)
        let rhsContent = content(rhs)
        if lhsContent != rhsContent { return canonicalText(lhsContent) < canonicalText(rhsContent) }
        return lhs.id.uuidString > rhs.id.uuidString
    }

    /// Вміст без полів, які об'єднуються окремо.
    private static func content(_ entry: Entry) -> Entry {
        var result = entry
        result.id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        result.createdAt = entry.updatedAt
        result.variants = nil
        return result
    }

    // MARK: - Варіанти

    private struct VariantCandidate {
        let variant: EntryVariant
        /// Варіант мови виділення (слово користувача) з версії-переможця.
        let isUserSelection: Bool
        let entryUpdatedAt: Date
    }

    /// Застарілі варіанти (D23) відкидаються. На мову: слово користувача > `ready` > пізніший `refreshedAt` >
    /// варіант новішої версії запису > вміст.
    private static func combineVariants(_ group: [Entry], winner: Entry) -> [String: EntryVariant]? {
        let winnerKey = TextNormalizer.key(winner.word)
        let winnerContent = content(winner)
        var best: [String: VariantCandidate] = [:]
        for entry in group {
            // Варіант має відповідати слову і свого запису, і переможця.
            let hasWinnerWord = TextNormalizer.key(entry.word) == winnerKey
            let sharesWinnerContent = content(entry) == winnerContent
            for (languageID, variant) in entry.variants ?? [:] {
                let isUserSelection = sharesWinnerContent && languageID == winner.sourceLanguage
                guard isUserSelection || (hasWinnerWord && variant.sourceKey == winnerKey) else { continue }
                let candidate = VariantCandidate(
                    variant: variant,
                    isUserSelection: isUserSelection,
                    entryUpdatedAt: entry.updatedAt
                )
                if let current = best[languageID], !precedes(current, candidate) { continue }
                best[languageID] = candidate
            }
        }
        return best.isEmpty ? nil : best.mapValues(\.variant)
    }

    private static func precedes(_ lhs: VariantCandidate, _ rhs: VariantCandidate) -> Bool {
        if lhs.isUserSelection != rhs.isUserSelection { return rhs.isUserSelection }
        let lhsReady = lhs.variant.status == .ready
        let rhsReady = rhs.variant.status == .ready
        if lhsReady != rhsReady { return rhsReady }
        let lhsRefreshed = lhs.variant.refreshedAt ?? .distantPast
        let rhsRefreshed = rhs.variant.refreshedAt ?? .distantPast
        if lhsRefreshed != rhsRefreshed { return lhsRefreshed < rhsRefreshed }
        if lhs.entryUpdatedAt != rhs.entryUpdatedAt { return lhs.entryUpdatedAt < rhs.entryUpdatedAt }
        return lhs.variant != rhs.variant && canonicalText(lhs.variant) < canonicalText(rhs.variant)
    }

    // MARK: - Канонічна форма

    /// Дати на диску — без дробових секунд. Без округлення імпортований запис з дробовим часом щоразу
    /// відрізнявся б від своєї копії у файлі.
    private static func roundingDates(_ entry: Entry) -> Entry {
        var result = entry
        result.createdAt = entry.createdAt.roundedDownToSecond
        result.updatedAt = entry.updatedAt.roundedDownToSecond
        result.variants = entry.variants?.mapValues { variant in
            var rounded = variant
            rounded.refreshedAt = variant.refreshedAt?.roundedDownToSecond
            return rounded
        }
        return result
    }

    /// Лише для однозначного вибору між різними версіями з однаковим часом.
    private static func canonicalText<Value: Encodable>(_ value: Value) -> String {
        guard let data = try? JSONCoding.makeEncoder().encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
