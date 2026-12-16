import Foundation

/// Оновлення одного варіанта запису (`DictionaryRepository.setVariants`, M7).
public struct VariantUpdate: Equatable, Sendable {
    public var entryID: UUID
    public var languageID: String
    public var variant: EntryVariant

    public init(entryID: UUID, languageID: String, variant: EntryVariant) {
        self.entryID = entryID
        self.languageID = languageID
        self.variant = variant
    }
}

/// Перше об'єднання зі спільним файлом (`DictionaryRepository.connectSynced`, I8b).
enum FirstMergeMode {
    /// Той самий спільний файл, що й минулого разу: звичайний merge з локальними позначками видалення.
    case resume
    /// Новий для пристрою файл: слова обох словників лишаються.
    case merge
    /// Новий для пристрою файл: локальний словник замінюється.
    case replace
}

/// Єдине джерело істини для записів словника. Кожна мутація: змінити копію → `store.save` →
/// лише після успіху замінити стан і розіслати знімок підписникам.
public actor DictionaryRepository {
    private let store: DictionaryStoring
    private let dateProvider: DateProvider
    private var entries: [Entry] = []
    /// I8: позначки видалення; зберігаються в тому ж файлі тим самим атомарним записом.
    private var deletions: [EntryDeletion] = []
    private var isLoaded = false
    private var continuations: [UUID: AsyncStream<[Entry]>.Continuation] = [:]

    public init(store: DictionaryStoring, dateProvider: DateProvider) {
        self.store = store
        self.dateProvider = dateProvider
    }

    /// Читає словник зі сховища (на старті). Помилки сховища (`StorageError`) передаються нагору.
    public func load() throws -> LoadResult {
        let result = try store.load()
        entries = result.file.entries
        deletions = result.file.deletions
        isLoaded = true
        broadcast()
        return result
    }

    public func allEntries() -> [Entry] {
        entries
    }

    public func entry(id: UUID) -> Entry? {
        entries.first { $0.id == id }
    }

    /// Запис тієї ж мовної пари, серед ключів якого (`Entry.dedupKeys()`: англійський `key(word)` і ключі
    /// ready-варіантів, D26) є `key(word)`. Для додавання нового слова (`add`, `AddWordUseCase`, ручне додавання).
    public func findDuplicate(of word: String, languagePair: String, excluding: UUID? = nil) -> Entry? {
        findDuplicate(keys: [TextNormalizer.key(word)], languagePair: languagePair, excluding: excluding)
    }

    /// M7 (D27): запис тієї ж пари, `dedupKeys()` якого перетинаються з `keys` — перевірка після відповіді Claude.
    public func findDuplicate(keys: Set<String>, languagePair: String, excluding: UUID?) -> Entry? {
        guard !keys.isEmpty else { return nil }
        return entries.first { entry in
            entry.id != excluding
                && entry.languagePair == languagePair
                && !entry.dedupKeys().isDisjoint(with: keys)
        }
    }

    /// Додає запис. Перевірка дубля (за всіма відображеннями, D26) і вставка — в одному виклику актора.
    @discardableResult
    public func add(_ draft: EntryDraft) throws -> Entry {
        try ensureLoaded()
        if let existing = findDuplicate(of: draft.word, languagePair: draft.languagePair) {
            throw RepositoryError.duplicate(existing)
        }
        let now = dateProvider.now()
        let draftEntry = Entry(
            id: UUID(),
            languagePair: draft.languagePair,
            word: draft.word,
            lemma: draft.lemma,
            partOfSpeech: draft.partOfSpeech,
            transcription: draft.transcription,
            translations: draft.translations,
            example: draft.example,
            status: draft.status,
            lastError: nil,
            createdAt: now,
            updatedAt: now,
            languageHint: draft.languageHint
        )
        let entry = DeletionIndex(deletions).revived(draftEntry, now: now)
        try commit(entries + [entry])
        return entry
    }

    /// Оновлює запис за `id`; `updatedAt` = зараз, `createdAt` зберігається з поточного стану.
    /// M7: збережені `variants` і `sourceLanguage` **зберігаються** (аргумент може бути застарілою копією
    /// редактора/`AppModel`), див. `update(_:replacingVariants:)`. I2a: так само зберігається `languageHint`
    /// (очищується, якщо запис збережено як `ready`).
    @discardableResult
    public func update(_ entry: Entry) throws -> Entry {
        try update(entry, replacingVariants: false)
    }

    /// I8: зміни з редактора, відкритого для `original`. Поки він був відкритий, запис міг змінитися (відповідь
    /// Claude) або отримати інший `id` (те саме слово з іншого пристрою). Тому на поточний запис переносяться лише
    /// поля, які змінив користувач. `ready`-запис лишається `ready`: інакше синхронізація скасувала б зміни, бо
    /// `ready` завжди перемагає незавершений запис.
    @discardableResult
    public func update(_ edited: Entry, openedFrom original: Entry) throws -> Entry {
        try ensureLoaded()
        guard let current = entries.first(where: { $0.id == edited.id })
            ?? entries.first(where: { WordIdentity($0) == WordIdentity(original) }) else {
            throw RepositoryError.notFound(edited.id)
        }
        var result = current
        func apply<Value: Equatable>(_ field: WritableKeyPath<Entry, Value>) {
            if edited[keyPath: field] != original[keyPath: field] {
                result[keyPath: field] = edited[keyPath: field]
            }
        }
        apply(\.word)
        apply(\.lemma)
        apply(\.partOfSpeech)
        apply(\.transcription)
        apply(\.translations)
        apply(\.example)
        if current.status == .ready {
            // `ready` без перекладів — невалідний запис.
            if result.translations.isEmpty { result.translations = current.translations }
        } else {
            apply(\.status)
            apply(\.lastError)
        }
        return try update(result)
    }

    /// `replacingVariants: true` — `variants`, `sourceLanguage` і `languageHint` беруться з аргументу (лише
    /// `EntryProcessor`).
    /// Дубль перевіряється **лише** за англійським `key(word)` проти англійських ключів інших записів пари і
    /// лише якщо ключ (або пара) змінився відносно збереженого запису (§6, M7). Варіанти дублів не перевіряються.
    @discardableResult
    public func update(_ entry: Entry, replacingVariants: Bool) throws -> Entry {
        try ensureLoaded()
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else {
            throw RepositoryError.notFound(entry.id)
        }
        let stored = entries[index]
        let newKey = TextNormalizer.key(entry.word)
        if newKey != TextNormalizer.key(stored.word) || entry.languagePair != stored.languagePair {
            let duplicate = entries.first { other in
                other.id != entry.id
                    && other.languagePair == entry.languagePair
                    && TextNormalizer.key(other.word) == newKey
            }
            if let duplicate {
                throw RepositoryError.duplicate(duplicate)
            }
        }
        var updated = entry
        if !replacingVariants {
            updated.variants = stored.variants
            updated.sourceLanguage = stored.sourceLanguage
            updated.languageHint = stored.languageHint
        }
        // I2a (DI13): підказка мови живе лише до `ready` (у т. ч. пара без renderings і ручне заповнення).
        if updated.status == .ready {
            updated.languageHint = nil
        }
        if updated.variants?.isEmpty == true {
            updated.variants = nil
        }
        updated.createdAt = stored.createdAt
        let now = dateProvider.now()
        updated.updatedAt = now
        updated = DeletionIndex(deletions).revived(updated, now: now)
        var newEntries = entries
        newEntries[index] = updated
        try commit(newEntries)
        return updated
    }

    /// M7: записує варіанти пакетом — **один** атомарний save. `Entry.updatedAt` не змінюється (D24).
    /// Оновлення пропускається (не помилка), якщо запису вже нема або `variant.sourceKey` не збігається з
    /// `key(поточного word)` (запис відредаговано під час запиту); виняток — варіант мови `sourceLanguage`
    /// запису (слово користувача, ніколи не застаріває). Дублі ніколи не перевіряються.
    /// - Returns: фактично оновлені записи (у порядку першої появи); нічого не застосовано → без save.
    @discardableResult
    public func setVariants(_ updates: [VariantUpdate]) throws -> [Entry] {
        try ensureLoaded()
        var newEntries = entries
        var changedOrder: [UUID] = []
        for update in updates {
            guard let index = newEntries.firstIndex(where: { $0.id == update.entryID }) else {
                continue
            }
            var entry = newEntries[index]
            let isSourceLanguageVariant = entry.sourceLanguage == update.languageID
            guard isSourceLanguageVariant || update.variant.sourceKey == TextNormalizer.key(entry.word) else {
                continue
            }
            var variants = entry.variants ?? [:]
            variants[update.languageID] = update.variant
            entry.variants = variants
            newEntries[index] = entry
            if !changedOrder.contains(entry.id) {
                changedOrder.append(entry.id)
            }
        }
        guard !changedOrder.isEmpty else { return [] }
        try commit(newEntries)
        return changedOrder.compactMap { id in newEntries.first { $0.id == id } }
    }

    /// I8: для `ready`-запису тим самим записом на диск додається позначка видалення. `pending`/`failed` не
    /// синхронізуються, тож позначка не потрібна — і не може видалити таке саме слово на іншому пристрої
    /// (зокрема службове видалення дубля, D27).
    public func delete(id: UUID) throws {
        try ensureLoaded()
        guard let entry = entries.first(where: { $0.id == id }) else {
            throw RepositoryError.notFound(id)
        }
        let remaining = entries.filter { $0.id != id }
        try commit(remaining, deletions: adding(deletionsOf: [entry], remaining: remaining))
    }

    /// Повна заміна вмісту (імпорт). Один атомарний запис.
    public func replaceAll(_ newEntries: [Entry]) throws {
        try replaceAll(newEntries, beforeSave: {})
    }

    /// Знімок записів для експорту; до успішного `load()` → `RepositoryError.notLoaded`
    /// (щоб не експортувати порожній словник замість незавантаженого).
    public func loadedEntries() throws -> [Entry] {
        try ensureLoaded()
        return entries
    }

    /// Імпорт у режимі «Об'єднати» (§10, D1): `ImportMerger.merge` з поточним станом і **один** атомарний запис —
    /// в одному виклику актора, тож паралельні зміни (черга, Services) не губляться між читанням і записом.
    /// Якщо нічого не додано й не оновлено — запису на диск нема.
    public func mergeImported(_ imported: [Entry]) throws -> ImportReport {
        try ensureLoaded()
        let merged = ImportMerger.merge(local: entries, imported: imported)
        if merged.report.added > 0 || merged.report.updated > 0 {
            // I8: слово, яке користувач імпортує після видалення, має лишитися і після синхронізації.
            let index = DeletionIndex(deletions)
            let now = dateProvider.now()
            try commit(merged.entries.map { index.revived($0, now: now) })
        }
        return merged.report
    }

    /// Повна заміна вмісту з підготовчим кроком (імпорт «Замінити»): `beforeSave` (бекап поточного файлу)
    /// виконується в тому ж виклику актора безпосередньо перед записом. Помилка `beforeSave` передається
    /// нагору без змін, і нічого не записується.
    /// I8: записи, яких немає в новому вмісті (ні за `id`, ні за словом), отримують позначки видалення.
    /// - Parameter overridingSync: `true`, якщо синхронізацію підключено: змінені записи отримують новий
    ///   `updatedAt`, інакше новіша версія з іншого пристрою скасувала б заміну.
    /// - Parameter unreadable: записи файлу, пропущені як невалідні: користувач їх не видаляв, тож позначок для
    ///   них немає.
    public func replaceAll(
        _ newEntries: [Entry],
        overridingSync: Bool = false,
        unreadable: [UnreadableEntry] = [],
        beforeSave: @Sendable () throws -> Void
    ) throws {
        try ensureLoaded()
        try beforeSave()

        let now = dateProvider.now()
        let newIDs = Set(newEntries.map(\.id) + unreadable.compactMap(\.id))
        let newKeys = Set(newEntries.map(WordIdentity.init) + unreadable.compactMap(\.identity))
        let removed = entries.filter { !newIDs.contains($0.id) && !newKeys.contains(WordIdentity($0)) }
        let newDeletions = adding(deletionsOf: removed, remaining: newEntries)

        let index = DeletionIndex(newDeletions)
        let currentByID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let currentByKey = Dictionary(entries.map { (WordIdentity($0), $0) }, uniquingKeysWith: { first, _ in first })
        let stamped = newEntries.map { entry -> Entry in
            var result = entry
            if overridingSync {
                let replaced = [currentByID[entry.id], currentByKey[WordIdentity(entry)]].compactMap { $0 }
                if !replaced.contains(entry) {
                    let latest = replaced.map { $0.updatedAt.addingTimeInterval(1) }.max() ?? now
                    result.updatedAt = max(now, latest)
                }
            }
            return index.revived(result, now: now)
        }
        try commit(stamped, deletions: newDeletions)
    }

    // MARK: - Синхронізація (I8)

    /// Поточний стан для синхронізації; до успішного `load()` → `RepositoryError.notLoaded`.
    public func syncState() throws -> SyncState {
        try ensureLoaded()
        return SyncState(entries: entries, deletions: deletions)
    }

    /// Об'єднує віддалений стан з поточним (`SyncMerger`) в одному виклику актора, тож паралельні зміни не
    /// губляться. Без змін — без запису на диск.
    /// - Returns: об'єднаний стан.
    @discardableResult
    public func mergeSynced(_ remote: SyncState) throws -> SyncState {
        try ensureLoaded()
        let current = SyncState(entries: entries, deletions: deletions)
        let merged = SyncMerger.merge(current, remote)
        if merged != current {
            try commit(merged.entries, deletions: merged.deletions)
        }
        return merged
    }

    /// I8b: перше об'єднання. Для нового файлу (`.merge`, `.replace`) локальні позначки видалення скидаються: вони
    /// стосуються іншого словника і не мають видаляти слова в цьому. З тієї ж причини `.merge` зберігає локальні
    /// `ready`-слова, яких немає у файлі, навіть якщо їх накриває його позначка.
    /// - Parameter beforeSave: виконується в тому ж виклику актора перед записом (навіть якщо змін немає); його
    ///   помилка передається нагору, і нічого не записується.
    func connectSynced(_ remote: SyncState, mode: FirstMergeMode, beforeSave: @Sendable () throws -> Void) throws {
        try ensureLoaded()
        let current = SyncState(entries: entries, deletions: deletions)
        let merged: SyncState
        switch mode {
        case .resume:
            merged = SyncMerger.merge(current, remote)
        case .merge:
            let remoteIDs = Set(remote.entries.map(\.id))
            let remoteWords = Set(remote.entries.map(WordIdentity.init))
            let index = DeletionIndex(remote.deletions)
            let now = dateProvider.now()
            let local = entries.map { entry -> Entry in
                guard !remoteIDs.contains(entry.id), !remoteWords.contains(WordIdentity(entry)) else { return entry }
                return index.revived(entry, now: now)
            }
            merged = SyncMerger.merge(SyncState(entries: local), remote)
        case .replace:
            merged = SyncMerger.merge(SyncState(), remote)
        }
        try beforeSave()
        if merged != current {
            try commit(merged.entries, deletions: merged.deletions)
        }
    }

    /// Потік знімків: одразу поточний стан, далі — після кожної успішної зміни.
    /// Буферизується лише найновіший знімок.
    public func changes() -> AsyncStream<[Entry]> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuations[id] = continuation
            continuation.yield(entries)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    // MARK: - Private

    private func ensureLoaded() throws {
        guard isLoaded else { throw RepositoryError.notLoaded }
    }

    /// Позначки для видалених `ready`-записів. Якщо в `remaining` є запис із тим самим словом (файл редагували
    /// вручну), позначка діє лише за `id`, щоб не видалити й його.
    private func adding(deletionsOf removed: [Entry], remaining: [Entry]) -> [EntryDeletion] {
        let now = dateProvider.now()
        let remainingWords = Set(remaining.map(WordIdentity.init))
        return SyncMerger.mergeDeletions(
            deletions,
            removed.filter { $0.status == .ready }.map {
                EntryDeletion(of: $0, at: now, includingKey: !remainingWords.contains(WordIdentity($0)))
            }
        )
    }

    /// - Parameter newDeletions: `nil` — позначки без змін.
    private func commit(_ newEntries: [Entry], deletions newDeletions: [EntryDeletion]? = nil) throws {
        let newDeletions = newDeletions ?? deletions
        let file = DictionaryFile(
            schemaVersion: DictionaryFile.currentSchemaVersion,
            exportedAt: nil,
            entries: newEntries,
            deletions: newDeletions
        )
        do {
            try store.save(file)
        } catch let error as StorageError {
            throw RepositoryError.storage(error.userMessage)
        } catch {
            throw RepositoryError.storage(error.localizedDescription)
        }
        entries = newEntries
        deletions = newDeletions
        broadcast()
    }

    private func broadcast() {
        for continuation in continuations.values {
            continuation.yield(entries)
        }
    }

    private func removeContinuation(id: UUID) {
        continuations[id] = nil
    }
}
