import Foundation

/// Кореневий об'єкт `dictionary.json` (і файлу експорту).
public struct DictionaryFile: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// Час останнього збереження/експорту (D4). При декодуванні необов'язковий.
    public var exportedAt: Date?
    public var entries: [Entry]
    /// I8: позначки видалення для синхронізації. Порожній масив не кодується — файл байт-у-байт як до I8.
    public var deletions: [EntryDeletion]

    public init(
        schemaVersion: Int = DictionaryFile.currentSchemaVersion,
        exportedAt: Date? = nil,
        entries: [Entry],
        deletions: [EntryDeletion] = []
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.entries = entries
        self.deletions = deletions
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, exportedAt, entries, deletions
    }

    /// Некоректні позначки відкидаються: вони не мають робити весь словник «зіпсованим».
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt)
        entries = try container.decode([Entry].self, forKey: .entries)
        let lenient = (try? container.decodeIfPresent([LenientDeletion].self, forKey: .deletions)) ?? nil
        deletions = (lenient ?? []).compactMap(\.value)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encodeIfPresent(exportedAt, forKey: .exportedAt)
        try container.encode(entries, forKey: .entries)
        if !deletions.isEmpty {
            try container.encode(deletions, forKey: .deletions)
        }
    }

    /// Порожній словник поточної версії схеми.
    public static var empty: DictionaryFile {
        DictionaryFile(schemaVersion: currentSchemaVersion, exportedAt: nil, entries: [])
    }
}

private struct LenientDeletion: Decodable {
    let value: EntryDeletion?

    init(from decoder: Decoder) throws {
        value = try? EntryDeletion(from: decoder)
    }
}
