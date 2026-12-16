import SwiftUI
import VocabCore

/// Точка входу iOS-застосунку (IOS_PLAN §2, §4). Композиція — `AppContainer.shared`; мова інтерфейсу — з налаштувань
/// на старті й миттєво після зміни (DI14: `L10n.setCurrent` у моделі + `.id(interfaceLanguage)` на корені, тож усе
/// дерево перебудовується з новими текстами; відкритий аркуш Налаштувань відновлюється з `Router`).
/// `scenePhase == .active` (зокрема перший запуск) → `MobileAppModel.becameActive()`: завантаження →
/// синхронізація (I8) → інжест inbox «Поділитися» (I3) → `processAll(.foreground)` → автодоповнення в режимі IT. I7: спостереження — на кореневому
/// view (`SceneActivationModifier`), а не на `Scene`: `Scene.onChange(of:initial:_:)` — лише iOS 17, а в `Scene`
/// немає `onAppear` для емуляції `initial` на iOS 16.
/// Явний `@MainActor`: `init()` звертається до `AppContainer.shared` і створює `@MainActor`-моделі синхронно
/// (не покладаємося на те, чи анотовано протокол `App` у конкретному SDK).
@main
@MainActor
struct VocabMobileApp: App {
    @StateObject private var model: MobileAppModel
    @StateObject private var router: Router

    init() {
        let container = AppContainer.shared
        L10n.setCurrent(container.settings.interfaceLanguage)
        _model = StateObject(wrappedValue: MobileAppModel(container: container))
        // I4: той самий `Router`, що й у `StartVoiceCaptureIntent` (`AppContainer.shared.router`).
        _router = StateObject(wrappedValue: container.router)
    }

    var body: some Scene {
        WindowGroup {
            EntryListView(model: model)
                .id(model.interfaceLanguage)
                .environmentObject(router)
                .onOpenURL { (url: URL) in
                    // Невідомий URL ігнорується; `voice` відкриває аркуш додавання в режимі голосу (I2b).
                    _ = router.open(url: url)
                }
                // Після `.id(_:)`: зміна мови інтерфейсу перебудовує вміст, але не цей модифікатор — початковий
                // виклик не повторюється.
                .modifier(SceneActivationModifier(model: model))
        }
    }
}

/// `scenePhase` сцени → `becameActive()` при кожному переході в `.active` і один раз при першій появі, якщо сцена
/// вже активна (`initial: true`; на iOS 16 — через `onChangeCompat`). `.background` → `movedToBackground()` (I8).
/// `scenePhase` у view — фаза його сцени (на iPhone сцена одна, тож це та сама фаза, що й на рівні `App`).
@MainActor
private struct SceneActivationModifier: ViewModifier {
    let model: MobileAppModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.onChangeCompat(of: scenePhase, initial: true) { (newPhase: ScenePhase) in
            let model = self.model
            if newPhase == .background {
                Task<Void, Never> { @MainActor in
                    await model.movedToBackground()
                }
            }
            guard newPhase == .active else { return }
            Task<Void, Never> { @MainActor in
                await model.becameActive()
            }
        }
    }
}
