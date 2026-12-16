import Foundation

/// Спільний файл ↔ `SyncState`. На відміну від читання локального файлу й імпорту, розбір **строгий**: якщо щось
/// було б мовчки відкинуто, наступний upload стер би це для всіх пристроїв.
enum SyncFile {
    static func parse(_ data: Data) throws -> SyncState {
        let decoder = JSONCoding.makeDecoder()
        guard let probe = try? decoder.decode(SchemaVersionProbe.self, from: data) else {
            throw SyncError.remoteInvalid
        }
        guard probe.schemaVersion <= DictionaryFile.currentSchemaVersion else {
            throw SyncError.remoteNewerSchema(probe.schemaVersion)
        }
        guard probe.schemaVersion == DictionaryFile.currentSchemaVersion,
              let file = try? decoder.decode(DictionaryFile.self, from: data),
              let raw = try? decoder.decode(RawFile.self, from: data),
              raw.deletions?.count ?? 0 == file.deletions.count,
              raw.entries.map({ $0.variants?.count ?? 0 }) == file.entries.map({ $0.variants?.count ?? 0 }) else {
            throw SyncError.remoteInvalid
        }
        return SyncState(entries: file.entries, deletions: file.deletions)
    }

    static func encode(_ state: SyncState, now: Date) throws -> Data {
        do {
            return try JSONCoding.makeEncoder().encode(
                DictionaryFile(exportedAt: now, entries: state.entries, deletions: state.deletions)
            )
        } catch {
            throw SyncError.localStorage(error.localizedDescription)
        }
    }

    /// Кількість елементів до того, як стійке декодування `DictionaryFile`/`Entry` відкине некоректні.
    private struct RawFile: Decodable {
        struct Item: Decodable {}
        struct RawEntry: Decodable {
            let variants: [String: Item]?
        }
        let entries: [RawEntry]
        let deletions: [Item]?
    }
}

extension SyncState {
    /// Те, що залишає пристрій: незавершені записи не відправляються (DS8).
    var outgoing: SyncState {
        SyncState(entries: entries.filter { $0.status == .ready }, deletions: deletions)
    }

    /// Рівність без урахування порядку: у кожного пристрою він свій, тож порівняння з порядком означало б
    /// нескінченні upload.
    func hasSameContent(as other: SyncState) -> Bool {
        func sorted(_ entries: [Entry]) -> [Entry] {
            entries.sorted { $0.id.uuidString < $1.id.uuidString }
        }
        return entries.count == other.entries.count
            && Set(deletions) == Set(other.deletions)
            && sorted(entries) == sorted(other.entries)
    }
}
