import Foundation

/// Тригери синхронізації, спільні для всіх застосунків (SYNC_PLAN §3.1): зміна словника і таймер. Поки Dropbox не
/// підключено, не робить запитів.
public actor SyncScheduler {
    public static let defaultChangeDelay: TimeInterval = 3
    public static let defaultInterval: TimeInterval = 600

    private let repository: DictionaryRepository
    private let sync: SyncService
    private let changeDelay: TimeInterval
    private let interval: TimeInterval

    private var tasks: [Task<Void, Never>] = []
    private var pendingChange: Task<Void, Never>?

    public init(
        repository: DictionaryRepository,
        sync: SyncService,
        changeDelay: TimeInterval = SyncScheduler.defaultChangeDelay,
        interval: TimeInterval = SyncScheduler.defaultInterval
    ) {
        self.repository = repository
        self.sync = sync
        self.changeDelay = changeDelay
        self.interval = interval
    }

    /// Повторний виклик нічого не змінює.
    public func start() {
        guard tasks.isEmpty else { return }
        tasks = [
            Task { [weak self, repository] in
                for await _ in await repository.changes() {
                    guard let self else { return }
                    await self.dictionaryChanged()
                }
            },
            Task { [sync, interval] in
                while await Self.sleep(interval) { await sync.sync() }
            },
        ]
    }

    public func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        pendingChange?.cancel()
        pendingChange = nil
    }

    /// Чекає, поки зміни припиняться. Цикл, який уже почався, скасування не перериває: `SyncService` виконує його
    /// в окремій задачі.
    private func dictionaryChanged() {
        guard !tasks.isEmpty else { return }
        pendingChange?.cancel()
        pendingChange = Task { [sync, changeDelay] in
            if await Self.sleep(changeDelay) { await sync.syncIfChanged() }
        }
    }

    /// - Returns: `false`, якщо задачу скасовано.
    private static func sleep(_ seconds: TimeInterval) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            return true
        } catch {
            return false
        }
    }
}
