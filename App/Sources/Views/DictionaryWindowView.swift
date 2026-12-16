import SwiftUI
import VocabCore

/// Записи, що чекають підтвердження видалення (один або кілька виділених рядків).
private struct PendingDeletion {
    let entries: [Entry]
}

/// Головне вікно: таблиця записів поточної сторінки (M6), пошук (слово/лема/переклад) і сортування по всьому
/// словнику (M5), пагінація (M6), ручне додавання, редагування, видалення, озвучення, «Повторити» для
/// pending/failed, «Повторити всі» (якщо є pending/failed записи).
struct DictionaryWindowView: View {
    @EnvironmentObject private var model: AppModel
    @State private var isAdding = false
    @State private var editingEntry: Entry?
    @State private var pendingDeletion: PendingDeletion?
    @State private var selection = Set<Entry.ID>()

    var body: some View {
        content
            .frame(minWidth: 720, minHeight: 420)
            // I8: відкриття вікна — тригер синхронізації.
            .task {
                await model.sync?.syncNow()
            }
            .searchable(text: $model.query.searchText, placement: .toolbar, prompt: L10n.text(.dictionarySearchPrompt))
            .toolbar {
                // M7: перемикач мови відображення EN | IT (прихований, якщо в пари немає мов відображення; U16).
                ToolbarItem(placement: .principal) {
                    if !model.renderings.isEmpty {
                        DisplayLanguagePicker()
                    }
                }
                ToolbarItem(placement: .automatic) {
                    BackfillToolbarControl()
                }
                ToolbarItem(placement: .automatic) {
                    Picker(selection: $model.query.sort) {
                        ForEach(EntrySort.allCases, id: \.self) { sort in
                            Text(sort.title).tag(sort)
                        }
                    } label: {
                        Label(L10n.text(.dictionarySort), systemImage: "arrow.up.arrow.down")
                    }
                    .pickerStyle(.menu)
                    .help(L10n.text(.dictionarySortHelp))
                    .disabled(!model.isLoaded)
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.isClaudeAvailable && model.hasRetryableEntries {
                        if model.isRetryingAll {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button {
                                Task { @MainActor in
                                    await model.retryAll()
                                }
                            } label: {
                                Label(L10n.text(.dictionaryRetryAll), systemImage: "arrow.clockwise")
                            }
                            .help(L10n.text(.dictionaryRetryAllHelp))
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        isAdding = true
                    } label: {
                        Label(L10n.text(.commonAdd), systemImage: "plus")
                    }
                    .help(L10n.text(.dictionaryAddHelp))
                    .disabled(!model.isLoaded)
                }
            }
            .sheet(isPresented: $isAdding) {
                AddEntryView()
                    .environmentObject(model)
            }
            .sheet(item: $editingEntry) { entry in
                EntryEditorView(entry: entry)
                    .environmentObject(model)
            }
            .confirmationDialog(
                deletionTitle,
                isPresented: deletionDialogBinding,
                titleVisibility: .visible,
                presenting: pendingDeletion
            ) { deletion in
                Button(Self.deleteButtonTitle(for: deletion.entries), role: .destructive) {
                    delete(deletion.entries)
                }
                Button(L10n.text(.commonCancel), role: .cancel) {}
            }
            // Зміна сторінки (у т.ч. скидання на 1 після пошуку/сортування/розміру) скидає виділення.
            .onChange(of: model.pageNumber) { _ in
                selection.removeAll()
            }
            // M7: перемикання мови відображення скидає виділення.
            .onChange(of: model.displayLanguageID) { _ in
                selection.removeAll()
            }
            .alert(L10n.text(.commonError), isPresented: operationErrorBinding) {
                Button(L10n.text(.commonOk)) {
                    model.operationError = nil
                }
            } message: {
                Text(model.operationError ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        if let loadError = model.loadError {
            messageView(systemImage: "exclamationmark.triangle", text: loadError)
        } else if !model.isLoaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                if let warning = model.loadWarning {
                    HStack(alignment: .top) {
                        Image(systemName: "exclamationmark.triangle")
                        Text(warning)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(L10n.text(.commonClose)) {
                            model.loadWarning = nil
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(10)
                    .background(Color.yellow.opacity(0.2))
                }
                if model.entries.isEmpty {
                    messageView(systemImage: "character.book.closed", text: L10n.text(.dictionaryEmpty))
                } else {
                    let page = model.currentPage
                    if page.totalCount == 0 {
                        messageView(
                            systemImage: "magnifyingglass",
                            text: L10n.text(.dictionaryNoResults, ["query": model.query.normalizedSearchText])
                        )
                    } else {
                        pageView(page)
                    }
                }
            }
        }
    }

    private func pageView(_ page: EntryPage) -> some View {
        VStack(spacing: 0) {
            EntryTableView(
                rows: model.displayedPage,
                selection: $selection,
                retryingIDs: model.retryingIDs,
                canRetry: model.isClaudeAvailable,
                canSpeak: model.isSpeechAvailable,
                variantTexts: model.activeRendering.map { RenderingLanguageTexts($0) },
                canRefreshVariant: model.isBackfillAvailable,
                onEdit: { entry in editingEntry = entry },
                onDelete: { entries in pendingDeletion = PendingDeletion(entries: entries) },
                onRetry: { entries in retry(entries) },
                onRefreshVariant: { entry in refreshVariant(entry) },
                onSpeak: { text, row in model.speak(text, display: row) }
            )
            if page.pageCount > 1 {
                Divider()
                PaginationBar(
                    page: page,
                    onPrevious: { model.previousPage() },
                    onNext: { model.nextPage() }
                )
            }
        }
    }

    /// «Повторити» для одного чи кількох записів — послідовно (черга й так обробляє записи по одному).
    private func retry(_ entries: [Entry]) {
        let ids = entries.map(\.id)
        Task { @MainActor in
            for id in ids {
                await model.retry(id: id)
            }
        }
    }

    /// M7: «Оновити італійський переклад» / «Повторити» для варіанта — рівно 1 запит.
    private func refreshVariant(_ entry: Entry) {
        let id = entry.id
        Task { @MainActor in
            await model.refreshVariant(id: id)
        }
    }

    /// Видалення після підтвердження; виділення скидається.
    private func delete(_ entries: [Entry]) {
        let ids = entries.map(\.id)
        selection.subtract(ids)
        Task { @MainActor in
            for id in ids {
                guard await model.delete(id: id) else { break }
            }
        }
    }

    private var deletionTitle: String {
        let count = pendingDeletion?.entries.count ?? 0
        return count > 1
            ? L10n.text(.dictionaryDeleteTitleMany, ["count": String(count)])
            : L10n.text(.dictionaryDeleteTitleOne)
    }

    private static func deleteButtonTitle(for entries: [Entry]) -> String {
        if entries.count == 1, let entry = entries.first {
            return L10n.text(.dictionaryDeleteOne, ["word": entry.word])
        }
        return L10n.text(.dictionaryDeleteSelected, ["count": String(entries.count)])
    }

    private func messageView(systemImage: String, text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundColor(.secondary)
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deletionDialogBinding: Binding<Bool> {
        Binding(
            get: { pendingDeletion != nil },
            set: { isPresented in
                if !isPresented {
                    pendingDeletion = nil
                }
            }
        )
    }

    /// Аркуші додавання/редагування показують свої помилки самі; тут — лише помилки з вікна (напр. видалення).
    private var operationErrorBinding: Binding<Bool> {
        Binding(
            get: { model.operationError != nil && !isAdding && editingEntry == nil },
            set: { isPresented in
                if !isPresented {
                    model.operationError = nil
                }
            }
        )
    }
}

/// M7: сегментований перемикач «EN | IT» (`pair.sourceShortTitle` + `renderings.map(\.shortTitle)`).
private struct DisplayLanguagePicker: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Picker(L10n.text(.dictionaryLanguagePicker), selection: $model.displayLanguageSelection) {
            Text(model.currentPair?.sourceShortTitle ?? "EN")
                .tag(String?.none)
            ForEach(model.renderings, id: \.id) { rendering in
                Text(rendering.shortTitle)
                    .tag(String?.some(rendering.id))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help(L10n.text(.dictionaryLanguageHelp))
        .disabled(!model.isLoaded)
    }
}

/// M7: «Доповнити італійською (N)» (лише в режимі мови варіанта і N > 0) та індикатор проходу доповнення.
private struct BackfillToolbarControl: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let rendering = model.activeRendering, model.isBackfillAvailable {
            let texts = RenderingLanguageTexts(rendering)
            if model.isBackfilling {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(texts.backfillProgress)
                        .foregroundColor(Color.secondary)
                }
            } else if model.backfillableCount > 0 {
                Button {
                    Task { @MainActor in
                        await model.backfillAll()
                    }
                } label: {
                    Text(verbatim: "\(texts.backfillTitle) (\(model.backfillableCount))")
                }
                .help(L10n.text(.dictionaryBackfillHelp))
            }
        }
    }
}
