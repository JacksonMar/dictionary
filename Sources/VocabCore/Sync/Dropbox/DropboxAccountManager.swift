import Foundation

/// Вхід, перше підключення і відключення Dropbox (SYNC_PLAN §4).
///
/// До завершення входу токени, код і `code_verifier` — лише в пам'яті. Підключення записується в такому порядку:
/// бекап → старе підключення знято → refresh token у Keychain → словник → нове підключення. Тож після збою на
/// будь-якому кроці пристрій або підключений повністю, або відключений.
public actor DropboxAccountManager {
    private struct PendingLogin {
        let oauth: DropboxOAuth
        let dictionaryName: String
        let pkce: PKCEPair
        /// Є після обміну коду. Код одноразовий, тому після збою мережі обмін не повторюється.
        var session: (refreshToken: String, client: DropboxClient)?
    }

    private let sync: SyncService
    private let settings: SettingsStore
    private let secrets: SecretStore
    private let transport: HTTPTransport
    private let hasher: SHA256Hashing
    private let dateProvider: DateProvider
    private let logger: RedactingLogger?
    private let registerSecret: @Sendable (String) -> Void
    private let backup: @Sendable () throws -> Void

    private var pending: PendingLogin?
    private var client: DropboxClient?
    private var isWorking = false

    /// - Parameters:
    ///   - registerSecret: додає значення до секретів `RedactingLogger` (DS4).
    ///   - backup: копія локального словника перед першим об'єднанням.
    public init(
        sync: SyncService,
        settings: SettingsStore,
        secrets: SecretStore,
        transport: HTTPTransport,
        hasher: SHA256Hashing,
        dateProvider: DateProvider = SystemDateProvider(),
        logger: RedactingLogger? = nil,
        registerSecret: @escaping @Sendable (String) -> Void,
        backup: @escaping @Sendable () throws -> Void
    ) {
        self.sync = sync
        self.settings = settings
        self.secrets = secrets
        self.transport = transport
        self.hasher = hasher
        self.dateProvider = dateProvider
        self.logger = logger
        self.registerSecret = registerSecret
        self.backup = backup
    }

    /// Старт застосунку: вмикає `SyncService`, якщо пристрій підключено. Мережу не використовує. Повторний виклик
    /// безпечний (напр. якщо Keychain був недоступний).
    public func restore() async {
        guard client == nil, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        guard let connection = settings.syncConnection, connection.isActive else {
            // Keychain переживає видалення застосунку, а налаштування — ні: токен без підключення зайвий.
            if pending == nil { try? secrets.deleteSecret(for: .dropboxRefreshToken) }
            return
        }
        do {
            guard let refreshToken = try secrets.readSecret(for: .dropboxRefreshToken) else {
                await sync.deactivate(error: .signInRequired)
                return
            }
            let client = makeClient(oauth: makeOAuth(connection.target.appKey), refreshToken: refreshToken)
            self.client = client
            await sync.activate(
                DropboxDictionaryStore(client: client, dictionaryName: connection.target.dictionaryName)
            )
        } catch {
            await sync.deactivate(error: SyncError.from(error))
        }
    }

    /// Починає вхід з App key і назвою словника з налаштувань.
    /// - Returns: сторінка Dropbox, яку слід відкрити в браузері.
    public func beginLogin() throws -> URL {
        guard !isWorking else { throw SyncError.busy }
        guard let appKey = settings.dropboxAppKey, DropboxOAuth.isValidAppKey(appKey) else {
            throw SyncError.invalidAppKey
        }
        let name = settings.syncDictionaryName
        guard DropboxDictionaryStore.isValidName(name) else { throw SyncError.invalidDictionaryName }

        let pkce = PKCEPair.random(hasher: hasher)
        registerSecret(pkce.verifier)
        let oauth = makeOAuth(appKey)
        guard let url = oauth.authorizationURL(challenge: pkce.challenge) else { throw SyncError.invalidAppKey }
        revokeInBackground(pending?.session?.client)
        pending = PendingLogin(oauth: oauth, dictionaryName: name, pkce: pkce)
        return url
    }

    /// Код, який показав Dropbox. `.needsChoice` → запитати користувача і викликати `finishLogin(choice:)` або
    /// `cancelLogin()`. Після помилки мережі можна викликати знову.
    public func finishLogin(code: String) async throws -> FirstSyncResult {
        try await exclusively {
            guard let login = self.pending else { throw SyncError.loginNotStarted }
            if login.session == nil {
                let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !code.isEmpty else { throw SyncError.invalidLoginCode }
                self.registerSecret(code)
                let tokens = try await login.oauth.exchange(code: code, verifier: login.pkce.verifier)
                guard let refreshToken = tokens.refreshToken else { throw SyncError.invalidLoginCode }
                let client = self.makeClient(oauth: login.oauth, refreshToken: refreshToken, initial: tokens)
                self.pending?.session = (refreshToken, client)
            }
            return try await self.connect(choice: nil)
        }
    }

    public func finishLogin(choice: FirstSyncChoice) async throws -> FirstSyncResult {
        try await exclusively { try await self.connect(choice: choice) }
    }

    /// «Скасувати»: словник, Keychain і наявне підключення не змінюються. Поки триває `finishLogin` — `.busy`.
    public func cancelLogin() async throws {
        try await exclusively {
            let session = self.pending?.session
            self.pending = nil
            try? await session?.client.revoke()
        }
    }

    /// Видаляє токен з пристрою і відкликає його в Dropbox. Локальний словник і файл у Dropbox лишаються.
    /// - Returns: `false`, якщо відкликати не вдалося (напр. немає мережі): доступ можна зняти на сайті Dropbox.
    @discardableResult
    public func disconnect() async throws -> Bool {
        try await exclusively {
            self.revokeInBackground(self.pending?.session?.client)
            self.pending = nil
            let client = self.client
            self.client = nil
            await self.sync.deactivate()
            if var connection = self.settings.syncConnection {
                connection.isActive = false
                self.settings.syncConnection = connection
            }
            // Токен, який не вдалося видалити з Keychain, тим паче має бути відкликаний.
            let deletion = Result { try self.secrets.deleteSecret(for: .dropboxRefreshToken) }
            var isRevoked = false
            do {
                try await client?.revoke()
                isRevoked = client != nil
            } catch {
                // Доступ уже відкликано на сайті Dropbox.
                isRevoked = SyncError.from(error) == .signInRequired
            }
            if case .failure(let error) = deletion { throw SyncError.from(error) }
            return isRevoked
        }
    }

    // MARK: - Private

    private func connect(choice: FirstSyncChoice?) async throws -> FirstSyncResult {
        guard let login = pending, let session = login.session else { throw SyncError.loginNotStarted }
        let account = try await session.client.account()
        let connection = SyncConnection(
            target: SyncTarget(
                appKey: login.oauth.appKey, accountID: account.id, dictionaryName: login.dictionaryName
            ),
            accountName: account.name,
            isActive: true
        )
        let settings = self.settings
        let secrets = self.secrets
        let backup = self.backup
        let previous = settings.syncConnection
        let isKnown = previous?.target.isSameFile(as: connection.target) ?? false
        var inactive = previous
        inactive?.isActive = false
        // Стан на випадок збою між записом словника і `didConnect`. Відомий файл лишається відомим, інакше після
        // нового входу слова, видалені тут до збою, повернулися б.
        let interrupted = isKnown ? inactive : nil

        do {
            let result = try await sync.connect(
                DropboxDictionaryStore(client: session.client, dictionaryName: login.dictionaryName),
                isKnownDictionary: isKnown,
                choice: choice,
                beforeSave: {
                    try backup()
                    // Новий токен ніколи не має діяти разом зі старим підключенням: то був би чужий словник.
                    settings.syncConnection = interrupted
                    do {
                        try secrets.writeSecret(session.refreshToken, for: .dropboxRefreshToken)
                    } catch {
                        settings.syncConnection = previous
                        throw error
                    }
                },
                didConnect: {
                    if !isKnown { settings.lastSyncedAt = nil }
                    settings.syncConnection = connection
                }
            )
            if result == .connected {
                revokeInBackground(client)
                client = session.client
                pending = nil
            }
            return result
        } catch {
            if settings.syncConnection?.isActive != true {
                // Словник не змінено, тож він і далі відповідає попередньому файлу.
                settings.syncConnection = inactive
                try? secrets.deleteSecret(for: .dropboxRefreshToken)
                // Токен уже замінено: старе підключення більше не діє.
                if previous?.isActive == true {
                    revokeInBackground(client)
                    client = nil
                    await sync.deactivate(error: SyncError.from(error))
                }
            }
            throw error
        }
    }

    /// Токен, який більше не потрібен. Результат не впливає на дію користувача, тож вона на нього не чекає.
    private func revokeInBackground(_ client: DropboxClient?) {
        guard let client else { return }
        Task { try? await client.revoke() }
    }

    /// Дії входу й виходу не перетинаються: подвійне натискання не витрачає одноразовий код удруге.
    private func exclusively<Value>(_ operation: () async throws -> Value) async throws -> Value {
        guard !isWorking else { throw SyncError.busy }
        isWorking = true
        defer { isWorking = false }
        return try await operation()
    }

    private func makeOAuth(_ appKey: String) -> DropboxOAuth {
        DropboxOAuth(appKey: appKey, transport: transport, dateProvider: dateProvider, logger: logger)
    }

    private func makeClient(
        oauth: DropboxOAuth,
        refreshToken: String,
        initial: DropboxTokens? = nil
    ) -> DropboxClient {
        DropboxClient(
            tokens: DropboxTokenProvider(
                oauth: oauth, refreshToken: refreshToken, initial: initial, registerSecret: registerSecret
            ),
            transport: transport,
            logger: logger
        )
    }
}
