import Foundation

/// Спільний файл, з яким синхронізується пристрій. Інший App key — це інша App folder, тобто інший файл.
public struct SyncTarget: Codable, Equatable, Sendable {
    public var appKey: String
    public var accountID: String
    public var dictionaryName: String

    public init(appKey: String, accountID: String, dictionaryName: String) {
        self.appKey = appKey
        self.accountID = accountID
        self.dictionaryName = dictionaryName
    }

    /// Dropbox не розрізняє регістр у назвах файлів.
    public func isSameFile(as other: SyncTarget) -> Bool {
        appKey == other.appKey
            && accountID == other.accountID
            && dictionaryName.lowercased() == other.dictionaryName.lowercased()
    }
}

/// Підключення до Dropbox. Секретів не містить.
public struct SyncConnection: Codable, Equatable, Sendable {
    public var target: SyncTarget
    /// Ім'я акаунта для UI.
    public var accountName: String
    /// `false` після «Відключити»: `target` лишається, щоб повторне підключення до того самого файлу не
    /// запитувало про об'єднання і враховувало видалені тим часом слова.
    public var isActive: Bool

    public init(target: SyncTarget, accountName: String, isActive: Bool) {
        self.target = target
        self.accountName = accountName
        self.isActive = isActive
    }
}
