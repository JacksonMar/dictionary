import SwiftUI
import VocabCore

/// Розділ Налаштувань «Синхронізація (Dropbox)» (SYNC_PLAN §4). Спільний з iOS.
struct SyncSettingsSection: View {
    @ObservedObject var sync: SyncModel
    @Environment(\.openURL) private var openURL

    private static let consoleURL = URL(string: "https://www.dropbox.com/developers/apps")

    var body: some View {
        Section {
            switch sync.step {
            case .none:
                if sync.isConnected {
                    connected
                } else {
                    disconnected
                }
            case .enteringCode(let page):
                codeEntry(page: page)
            case .choosing(let localCount, let remoteCount):
                choice(localCount: localCount, remoteCount: remoteCount)
            }
            if let message = sync.message {
                errorText(message)
            }
        } header: {
            Text(L10n.text(.settingsSectionSync))
                #if os(macOS)
                .font(.headline)
                #endif
        }
    }

    // MARK: - Не підключено

    @ViewBuilder
    private var disconnected: some View {
        field(.syncAppKey, text: $sync.appKeyInput)
        field(.syncDictionaryName, text: $sync.dictionaryNameInput)
        hint(L10n.text(.syncSetupHint))
        buttonRow {
            Button(L10n.text(.syncConnect)) { connect() }
                .disabled(sync.isWorking || trimmed(sync.appKeyInput).isEmpty)
            if let url = Self.consoleURL {
                Link(L10n.text(.syncOpenConsole), destination: url)
            }
            progress(sync.isWorking)
        }
    }

    // MARK: - Вхід

    @ViewBuilder
    private func codeEntry(page: URL) -> some View {
        hint(L10n.text(.syncCodeHint))
        field(.syncCode, text: $sync.codeInput)
            .onSubmit { confirm() }
        buttonRow {
            Button(L10n.text(.syncConfirmCode)) { confirm() }
                .disabled(sync.isWorking || trimmed(sync.codeInput).isEmpty)
            Button(L10n.text(.syncOpenPage)) { openURL(page) }
            Button(L10n.text(.commonCancel)) { cancel() }
                .disabled(sync.isWorking)
            progress(sync.isWorking)
        }
    }

    @ViewBuilder
    private func choice(localCount: Int, remoteCount: Int) -> some View {
        Text(L10n.text(.syncChoiceTitle, ["local": String(localCount), "remote": String(remoteCount)]))
            .fixedSize(horizontal: false, vertical: true)
        hint(L10n.text(.syncChoiceHint))
        buttonRow {
            Button(L10n.text(.syncChoiceMerge)) { choose(.merge) }
            Button(L10n.text(.syncChoiceTakeRemote)) { choose(.takeRemote) }
            Button(L10n.text(.commonCancel)) { cancel() }
            progress(sync.isWorking)
        }
        .disabled(sync.isWorking)
    }

    // MARK: - Підключено

    @ViewBuilder
    private var connected: some View {
        if let connection = sync.connection {
            Label(
                L10n.text(.syncAccount, ["name": connection.accountName, "dictionary": connection.target.dictionaryName]),
                systemImage: sync.needsSignIn ? "exclamationmark.triangle" : "checkmark.seal"
            )
            .foregroundColor(sync.needsSignIn ? .orange : .secondary)
        }
        hint(lastSyncedText)
        if let error = sync.status.lastError, sync.message == nil {
            errorText(error.userMessage)
        }
        buttonRow {
            if sync.needsSignIn {
                Button(L10n.text(.syncSignInAgain)) { connect() }
            } else {
                Button(L10n.text(.syncNow)) {
                    Task { @MainActor in await sync.syncNow() }
                }
                .disabled(sync.isSyncing)
            }
            Button(L10n.text(.syncDisconnect), role: .destructive) {
                Task { @MainActor in await sync.disconnect() }
            }
            progress(sync.isWorking || sync.isSyncing)
        }
        .disabled(sync.isWorking)
    }

    private var lastSyncedText: String {
        guard let date = sync.status.lastSyncedAt else { return L10n.text(.syncNever) }
        let locale = Locale(identifier: L10n.current.rawValue)
        return L10n.text(.syncLast, ["time": date.formatted(.dateTime.day().month().hour().minute().locale(locale))])
    }

    // MARK: - Дії

    private func connect() {
        Task { @MainActor in
            if let page = await sync.connect() { openURL(page) }
        }
    }

    private func confirm() {
        guard !sync.isWorking, !trimmed(sync.codeInput).isEmpty else { return }
        Task { @MainActor in await sync.confirmCode() }
    }

    private func choose(_ choice: FirstSyncChoice) {
        Task { @MainActor in await sync.choose(choice) }
    }

    private func cancel() {
        Task { @MainActor in await sync.cancelConnecting() }
    }

    // MARK: - Елементи

    /// На iOS `TextField` показує назву лише в порожньому полі, тому вона стоїть поруч.
    @ViewBuilder
    private func field(_ title: L10nKey, text: Binding<String>) -> some View {
        #if os(iOS)
        LabeledContent(L10n.text(title)) {
            TextField(L10n.text(title), text: text)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        #else
        TextField(L10n.text(title), text: text)
            .autocorrectionDisabled()
        #endif
    }

    /// Кнопки в рядок, а якщо не вміщуються (iPhone) — у стовпчик.
    private func buttonRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let buttons = content()
        return ViewThatFits(in: .horizontal) {
            HStack {
                buttons
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 8) {
                buttons
            }
        }
        .buttonStyle(.bordered)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func errorText(_ text: String) -> some View {
        Text(text)
            .foregroundColor(.red)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func progress(_ isVisible: Bool) -> some View {
        if isVisible {
            ProgressView()
                .controlSize(.small)
        }
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
