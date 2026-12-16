import Foundation

/// Відповідь користувача, коли і локальний словник, і файл у Dropbox непорожні (SYNC_PLAN §4).
public enum FirstSyncChoice: Sendable, Equatable {
    case merge
    case takeRemote
}

public enum FirstSyncResult: Sendable, Equatable {
    /// Нічого не змінено: спершу користувач має вибрати `FirstSyncChoice`.
    case needsChoice(localCount: Int, remoteCount: Int)
    case connected
}

public struct SyncStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case disconnected
        case idle
        case syncing
    }

    public var phase: Phase
    public var lastSyncedAt: Date?
    public var lastError: SyncError?

    public init(phase: Phase, lastSyncedAt: Date?, lastError: SyncError?) {
        self.phase = phase
        self.lastSyncedAt = lastSyncedAt
        self.lastError = lastError
    }
}

/// Цикл «download → merge → upload» (SYNC_PLAN §3). Одночасно працює одна операція; `sync()` під час неї чекає на
/// її завершення. Зміни, зроблені під час циклу, відправляє наступний цикл тієї ж операції.
public actor SyncService {
    static let maxConflictAttempts = 5
    /// Захист від нескінченної роботи, якщо словник змінюється безперервно. Решту забере наступний тригер.
    static let maxCycles = 5
    /// Пауза після 429 без `Retry-After`.
    static let defaultRateLimitDelay: TimeInterval = 30

    private let repository: DictionaryRepository
    private let settings: SettingsStore
    private let dateProvider: DateProvider
    private let logger: RedactingLogger?

    private var store: RemoteDictionaryStore?
    /// Стан, який востаннє збігався зі спільним файлом.
    private var lastSynced: SyncState?
    private var pausedUntil: Date?
    private var running: Task<Void, Never>?
    private var status: SyncStatus
    private var continuations: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]

    public init(
        repository: DictionaryRepository,
        settings: SettingsStore,
        dateProvider: DateProvider = SystemDateProvider(),
        logger: RedactingLogger? = nil
    ) {
        self.repository = repository
        self.settings = settings
        self.dateProvider = dateProvider
        self.logger = logger
        status = SyncStatus(phase: .disconnected, lastSyncedAt: settings.lastSyncedAt, lastError: nil)
    }

    // MARK: - Стан

    public var currentStatus: SyncStatus { status }

    /// Одразу поточний стан, далі — кожна зміна (лише найновіша).
    public func statusUpdates() -> AsyncStream<SyncStatus> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuations[id] = continuation
            continuation.yield(status)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    // MARK: - Підключення

    /// Відновлює наявне підключення (старт застосунку). Мережу не використовує.
    func activate(_ store: RemoteDictionaryStore) {
        self.store = store
        lastSynced = nil
        pausedUntil = nil
        status.lastSyncedAt = settings.lastSyncedAt
        updateStatus(phase: running == nil ? .idle : .syncing, error: nil)
    }

    /// Незавершений цикл не змінить словник і не зробить upload після цього виклику.
    func deactivate(error: SyncError? = nil) {
        store = nil
        lastSynced = nil
        pausedUntil = nil
        updateStatus(phase: .disconnected, error: error)
    }

    /// Перше об'єднання з файлом `store`. Будь-яка помилка або `.needsChoice` означає, що нічого не змінено.
    /// Після локального об'єднання одразу йде звичайний цикл; його помилка — лише в `currentStatus`, бо
    /// підключення вже відбулося.
    /// - Parameters:
    ///   - isKnownDictionary: пристрій уже синхронізувався саме з цим файлом: запитання не потрібне, локальні
    ///     позначки видалення чинні.
    ///   - beforeSave: бекап і збереження токена; виконується безпосередньо перед зміною словника.
    ///   - didConnect: фіксує підключення після зміни словника, до першого upload.
    func connect(
        _ store: RemoteDictionaryStore,
        isKnownDictionary: Bool,
        choice: FirstSyncChoice?,
        beforeSave: @escaping @Sendable () throws -> Void,
        didConnect: @escaping @Sendable () -> Void
    ) async throws -> FirstSyncResult {
        while let running { await running.value }
        let operation = Task { () -> Result<FirstSyncResult, SyncError> in
            do {
                let result = try await self.firstMerge(
                    with: store, isKnownDictionary: isKnownDictionary, choice: choice, beforeSave: beforeSave
                )
                guard result == .connected else {
                    self.running = nil
                    return .success(result)
                }
            } catch {
                self.running = nil
                return .failure(SyncError.from(error))
            }
            didConnect()
            self.activate(store)
            await self.runCycles()
            return .success(.connected)
        }
        running = Task { _ = await operation.value }
        return try await operation.value.get()
    }

    // MARK: - Синхронізація

    /// Повний цикл. Якщо операція вже триває, чекає на неї.
    @discardableResult
    public func sync() async -> SyncStatus {
        if let running {
            await running.value
            return status
        }
        guard store != nil else { return status }
        if let pausedUntil, pausedUntil > dateProvider.now() { return status }
        let task = Task { await self.runCycles() }
        running = task
        await task.value
        return status
    }

    /// Тригер «словник змінився»: зміни, які прийшли з Dropbox, нового циклу не запускають.
    @discardableResult
    public func syncIfChanged() async -> SyncStatus {
        guard store != nil, await hasLocalChanges() else { return status }
        return await sync()
    }

    /// Синхронізація перед чергою Claude: повертається не пізніше ніж через `limit` секунд. Сам цикл після цього
    /// триває далі.
    /// - Parameter preparation: робота, яка має завершитися до циклу (відновлення підключення); входить у `limit`.
    public func sync(
        waitingAtMost limit: TimeInterval,
        after preparation: (@Sendable () async -> Void)? = nil
    ) async {
        guard store != nil || preparation != nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = OneShotContinuation(continuation)
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
                gate.resume()
            }
            Task {
                await preparation?()
                await self.sync()
                gate.resume()
                timer.cancel()
            }
        }
    }

    // MARK: - Private

    private func firstMerge(
        with store: RemoteDictionaryStore,
        isKnownDictionary: Bool,
        choice: FirstSyncChoice?,
        beforeSave: @Sendable () throws -> Void
    ) async throws -> FirstSyncResult {
        let remote = try await Self.download(from: store).state
        let local = try await repository.syncState()
        let mode: FirstMergeMode
        if isKnownDictionary {
            mode = .resume
        } else if local.entries.isEmpty || remote.entries.isEmpty {
            mode = .merge
        } else if let choice {
            mode = choice == .merge ? .merge : .replace
        } else {
            return .needsChoice(localCount: local.entries.count, remoteCount: remote.entries.count)
        }
        try await repository.connectSynced(remote, mode: mode, beforeSave: beforeSave)
        return .connected
    }

    /// Останньою дією звільняє `running` — без `await` після перевірки змін, тож зміна не загубиться між ними.
    private func runCycles() async {
        defer { running = nil }
        updateStatus(phase: .syncing, error: status.lastError)
        var failure: SyncError?
        for _ in 0..<Self.maxCycles {
            do {
                try await runCycle()
            } catch {
                failure = SyncError.from(error)
                break
            }
            guard await hasLocalChanges() else { break }
        }
        // Під час циклу користувач міг натиснути «Відключити».
        guard store != nil else { return }
        if let failure {
            logger?.error("Sync failed: \(failure.logName)")
            if case .rateLimited(let retryAfter) = failure {
                pausedUntil = dateProvider.now().addingTimeInterval(retryAfter ?? Self.defaultRateLimitDelay)
            }
            updateStatus(phase: .idle, error: failure)
        } else {
            let now = dateProvider.now()
            settings.lastSyncedAt = now
            status.lastSyncedAt = now
            updateStatus(phase: .idle, error: nil)
        }
    }

    private func runCycle() async throws {
        var attempt = 1
        while true {
            guard let store else { throw SyncError.notConnected }
            let remote = try await Self.download(from: store)
            guard self.store != nil else { throw SyncError.notConnected }
            let outgoing = try await repository.mergeSynced(remote.state).outgoing
            do {
                let uploaded = try await uploadIfNeeded(outgoing, over: remote, to: store)
                lastSynced = outgoing
                logger?.info("Sync ok: entries=\(outgoing.entries.count) uploaded=\(uploaded)")
                return
            } catch SyncError.conflict where attempt < Self.maxConflictAttempts {
                attempt += 1
            }
        }
    }

    private func uploadIfNeeded(
        _ outgoing: SyncState,
        over remote: RemoteSnapshot,
        to store: RemoteDictionaryStore
    ) async throws -> Bool {
        if remote.revision != nil, outgoing.hasSameContent(as: remote.state) { return false }
        // Порожній словник не створює файлу.
        if remote.revision == nil, outgoing.entries.isEmpty, outgoing.deletions.isEmpty { return false }

        let data = try SyncFile.encode(outgoing, now: dateProvider.now())
        // Порівнюємо те, що прочитає інший пристрій: різниця, яка зникає у файлі, не варта upload. Заразом
        // перевіряємо, що він зможе прочитати файл.
        let readBack: SyncState
        do {
            readBack = try SyncFile.parse(data)
        } catch {
            throw SyncError.localStorage(L10n.text(.syncErrorLocalInvalid))
        }
        if remote.revision != nil, readBack.hasSameContent(as: remote.state) { return false }

        guard self.store != nil else { throw SyncError.notConnected }
        try await store.upload(data, replacing: remote.revision)
        return true
    }

    private struct RemoteSnapshot {
        var state: SyncState
        var revision: String?
    }

    private static func download(from store: RemoteDictionaryStore) async throws -> RemoteSnapshot {
        guard let file = try await store.download() else {
            return RemoteSnapshot(state: SyncState(), revision: nil)
        }
        return RemoteSnapshot(state: try SyncFile.parse(file.data), revision: file.revision)
    }

    private func hasLocalChanges() async -> Bool {
        guard let current = try? await repository.syncState().outgoing else { return false }
        guard let lastSynced else { return true }
        return !current.hasSameContent(as: lastSynced)
    }

    private func updateStatus(phase: SyncStatus.Phase, error: SyncError?) {
        status.phase = phase
        status.lastError = error
        for continuation in continuations.values {
            continuation.yield(status)
        }
    }

    private func removeContinuation(id: UUID) {
        continuations[id] = nil
    }
}

/// Відновлює очікування один раз — за першою з двох подій.
private final class OneShotContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
