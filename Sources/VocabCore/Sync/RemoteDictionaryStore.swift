import Foundation

/// Спільний файл словника та його версія.
public struct RemoteDictionaryFile: Equatable, Sendable {
    public var data: Data
    /// Непрозорий ідентифікатор версії (у Dropbox — `rev`).
    public var revision: String

    public init(data: Data, revision: String) {
        self.data = data
        self.revision = revision
    }
}

/// Місце обміну словником між пристроями (DS11). `SyncService` знає лише цей протокол.
public protocol RemoteDictionaryStore: Sendable {
    /// `nil` — файлу ще немає. Помилки — `SyncError`.
    func download() async throws -> RemoteDictionaryFile?
    /// Записує файл, лише якщо його поточна версія — `revision` (`nil` — файлу немає). Інакше кидає
    /// `SyncError.conflict` і нічого не змінює (DS9).
    func upload(_ data: Data, replacing revision: String?) async throws
}
