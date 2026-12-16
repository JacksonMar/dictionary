import Foundation

/// Позначка видалення запису (I8, SYNC_PLAN §2.2): без неї видалене слово повернулося б з іншого пристрою.
/// Створюється лише для `ready`-записів: `pending`/`failed` не синхронізуються (DS8).
public struct EntryDeletion: Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var languagePair: String
    /// `TextNormalizer.key(word)` видаленого запису. `nil` — позначка лише за `id`: запис не видалив користувач, а
    /// поглинув інший запис того самого слова (`SyncMerger`), або в словнику є ще один запис із цим словом.
    public var key: String?
    public var deletedAt: Date

    public init(id: UUID, languagePair: String, key: String?, deletedAt: Date) {
        self.id = id
        self.languagePair = languagePair
        self.key = key
        self.deletedAt = deletedAt
    }

    /// `deletedAt` ніколи не раніше за останню зміну запису (захист від відставання годинника).
    init(of entry: Entry, at now: Date, includingKey: Bool) {
        self.init(
            id: entry.id,
            languagePair: entry.languagePair,
            key: includingKey ? TextNormalizer.key(entry.word) : nil,
            deletedAt: max(now, entry.updatedAt)
        )
    }
}

/// Пошук позначок за `id` і за (`languagePair`, ключ слова).
struct DeletionIndex {
    private struct WordKey: Hashable {
        let languagePair: String
        let key: String
    }

    private var byID: [UUID: Date] = [:]
    private var byKey: [WordKey: Date] = [:]

    init(_ deletions: [EntryDeletion]) {
        for deletion in deletions {
            byID[deletion.id] = max(byID[deletion.id] ?? deletion.deletedAt, deletion.deletedAt)
            guard let key = deletion.key else { continue }
            let wordKey = WordKey(languagePair: deletion.languagePair, key: key)
            byKey[wordKey] = max(byKey[wordKey] ?? deletion.deletedAt, deletion.deletedAt)
        }
    }

    /// Найпізніша позначка, що стосується запису.
    func latestDeletion(of entry: Entry) -> Date? {
        if byID.isEmpty { return nil }
        let wordKey = WordKey(languagePair: entry.languagePair, key: TextNormalizer.key(entry.word))
        return [byID[entry.id], byKey[wordKey]].compactMap { $0 }.max()
    }

    /// Запис видалено: позначка не старіша за останню зміну запису.
    func covers(_ entry: Entry) -> Bool {
        guard let deletedAt = latestDeletion(of: entry) else { return false }
        return deletedAt.roundedDownToSecond >= entry.updatedAt.roundedDownToSecond
    }

    /// Запис, який користувач свідомо додав або імпортував: якщо його накриває позначка, `updatedAt` стає
    /// пізнішим за неї, щоб синхронізація не видалила запис знову.
    func revived(_ entry: Entry, now: Date) -> Entry {
        guard covers(entry), let deletedAt = latestDeletion(of: entry) else { return entry }
        var result = entry
        result.updatedAt = max(now, deletedAt.addingTimeInterval(1))
        return result
    }
}

extension Date {
    /// Точність дат у файлі. Порівняння для синхронізації мають давати той самий результат до і після запису.
    var roundedDownToSecond: Date {
        Date(timeIntervalSince1970: floor(timeIntervalSince1970))
    }
}
