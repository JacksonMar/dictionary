import Foundation
import VocabCore

/// Стан розділу «Синхронізація (Dropbox)» і точка входу для тригерів застосунку (SYNC_PLAN §3.1, §4). Спільний з iOS.
@MainActor
final class SyncModel: ObservableObject {
    /// Крок підключення.
    enum Step: Equatable {
        case none
        /// Сторінку Dropbox відкрито; чекаємо на код.
        case enteringCode(page: URL)
        /// Обидва словники непорожні: користувач вирішує, що з ними робити.
        case choosing(localCount: Int, remoteCount: Int)
    }

    /// Скільки черга Claude чекає на синхронізацію.
    static let queueWaitLimit: TimeInterval = 10

    @Published private(set) var status: SyncStatus
    @Published private(set) var connection: SyncConnection?
    @Published private(set) var step: Step = .none
    /// Триває дія користувача (підключення, відключення).
    @Published private(set) var isWorking = false
    /// Результат останньої дії користувача. Помилки самої синхронізації — у `status.lastError`.
    @Published private(set) var message: String?
    @Published var appKeyInput: String
    @Published var dictionaryNameInput: String
    @Published var codeInput = ""

    private let service: SyncService
    private let manager: DropboxAccountManager
    private let scheduler: SyncScheduler
    private let settings: SettingsStore
    /// Відновлення підключення; `nil` — ще не почалося.
    private var starting: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?

    init(service: SyncService, manager: DropboxAccountManager, scheduler: SyncScheduler, settings: SettingsStore) {
        self.service = service
        self.manager = manager
        self.scheduler = scheduler
        self.settings = settings
        status = SyncStatus(phase: .disconnected, lastSyncedAt: settings.lastSyncedAt, lastError: nil)
        connection = settings.syncConnection
        appKeyInput = settings.dropboxAppKey ?? ""
        dictionaryNameInput = settings.syncDictionaryName
    }

    deinit {
        statusTask?.cancel()
    }

    /// - Parameters:
    ///   - registerSecret: додає значення до секретів, які `logger` вирізає.
    ///   - backup: копія поточного файлу словника.
    ///   - runChange: див. `SyncScheduler.ChangeRunner`.
    static func make(
        repository: DictionaryRepository,
        settings: SettingsStore,
        secrets: SecretStore,
        transport: HTTPTransport,
        dateProvider: DateProvider = SystemDateProvider(),
        logger: RedactingLogger?,
        registerSecret: @escaping @Sendable (String) -> Void,
        backup: @escaping @Sendable () throws -> Void,
        changeDelay: TimeInterval = SyncScheduler.defaultChangeDelay,
        runChange: @escaping SyncScheduler.ChangeRunner = { await $0() }
    ) -> SyncModel {
        let service = SyncService(
            repository: repository, settings: settings, dateProvider: dateProvider, logger: logger
        )
        let manager = DropboxAccountManager(
            sync: service,
            settings: settings,
            secrets: secrets,
            transport: transport,
            hasher: CryptoSHA256Hasher(),
            dateProvider: dateProvider,
            logger: logger,
            registerSecret: registerSecret,
            backup: backup
        )
        return SyncModel(
            service: service,
            manager: manager,
            scheduler: SyncScheduler(
                repository: repository, sync: service, changeDelay: changeDelay, runChange: runChange
            ),
            settings: settings
        )
    }

    // MARK: - Стан

    /// Пристрій підключено, навіть якщо зараз потрібен повторний вхід.
    var isConnected: Bool {
        connection?.isActive == true
    }

    var isSyncing: Bool {
        status.phase == .syncing
    }

    /// Підключення є, але Dropbox більше не приймає токен або бракує дозволу.
    var needsSignIn: Bool {
        guard isConnected else { return false }
        switch status.lastError {
        case .signInRequired?, .missingScope?: return true
        default: return false
        }
    }

    // MARK: - Тригери

    /// Після завантаження словника. Мережу не використовує: першу синхронізацію робить `syncBeforeQueue()`.
    func start() async {
        await startRestoring().value
    }

    /// Те саме без очікування: Keychain може відповідати довго, а `syncBeforeQueue()` обмежує це очікування.
    @discardableResult
    func startRestoring() -> Task<Void, Never> {
        if let starting { return starting }
        let task = Task { @MainActor [service, manager, scheduler] in
            let updates = await service.statusUpdates()
            statusTask = Task { @MainActor [weak self] in
                for await status in updates {
                    self?.status = status
                }
            }
            await manager.restore()
            await scheduler.start()
        }
        starting = task
        return task
    }

    /// Перед чергою Claude: слово, перекладене на іншому пристрої, не потребує нового запиту.
    func syncBeforeQueue() async {
        guard let starting, isConnected else { return }
        await service.sync(waitingAtMost: Self.queueWaitLimit) { [manager] in
            await starting.value
            // Keychain міг бути недоступний на старті (заблокований екран).
            await manager.restore()
        }
    }

    /// Відправляє зміни, які ще чекають на паузу після редагування (iOS: застосунок згортається).
    func syncChanges() async {
        guard let starting, isConnected else { return }
        await starting.value
        await service.syncIfChanged()
    }

    /// «Синхронізувати зараз» і активація застосунку.
    func syncNow() async {
        guard let starting, isConnected else { return }
        await starting.value
        // Keychain міг бути недоступний на старті.
        await manager.restore()
        await service.sync()
    }

    // MARK: - Підключення

    /// «Підключити» / «Увійти знову».
    /// - Returns: сторінка Dropbox, яку слід відкрити в браузері; `nil` — помилка в `message`.
    func connect() async -> URL? {
        guard !isWorking else { return nil }
        // Поки пристрій підключено, App key і назва не змінюються (§4).
        if !isConnected {
            settings.dropboxAppKey = appKeyInput
            settings.syncDictionaryName = dictionaryNameInput
            appKeyInput = settings.dropboxAppKey ?? ""
            dictionaryNameInput = settings.syncDictionaryName
        }
        return await perform {
            let page = try await manager.beginLogin()
            codeInput = ""
            step = .enteringCode(page: page)
            return page
        }
    }

    func confirmCode() async {
        guard let result = await perform({ try await manager.finishLogin(code: codeInput) }) else { return }
        finish(result)
    }

    func choose(_ choice: FirstSyncChoice) async {
        guard let result = await perform({ try await manager.finishLogin(choice: choice) }) else { return }
        finish(result)
    }

    func cancelConnecting() async {
        let isDone: Void? = await perform { try await manager.cancelLogin() }
        guard isDone != nil else { return }
        codeInput = ""
        step = .none
    }

    func disconnect() async {
        let isRevoked = await perform { try await manager.disconnect() }
        codeInput = ""
        step = .none
        if isRevoked == false {
            message = L10n.text(.syncRevokeFailed)
        }
    }

    // MARK: - Private

    private func finish(_ result: FirstSyncResult) {
        codeInput = ""
        switch result {
        case .connected:
            step = .none
        case .needsChoice(let localCount, let remoteCount):
            step = .choosing(localCount: localCount, remoteCount: remoteCount)
        }
    }

    /// Виконує дію; помилку показує в `message`.
    private func perform<Value>(_ action: () async throws -> Value) async -> Value? {
        guard !isWorking else { return nil }
        isWorking = true
        message = nil
        defer {
            isWorking = false
            connection = settings.syncConnection
        }
        do {
            return try await action()
        } catch {
            message = (error as? SyncError)?.userMessage ?? error.localizedDescription
            if let error = error as? SyncError, Self.requiresNewLogin(error) {
                codeInput = ""
                step = .none
            }
            return nil
        }
    }

    /// Код уже використано або вхід втрачено: продовжити з поточного кроку неможливо.
    private static func requiresNewLogin(_ error: SyncError) -> Bool {
        switch error {
        case .loginNotStarted, .missingScope, .invalidAppKey, .signInRequired: return true
        default: return false
        }
    }
}
