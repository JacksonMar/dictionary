#if canImport(AppIntents)
import AppIntents

/// Готові команди Siri / Швидких команд / Spotlight (IOS_PLAN §7 I4). Кожна фраза містить `\(.applicationName)`
/// (вимога App Shortcuts). Рядковий параметр (`text`) у фразу не вбудовується — Siri перепитає «Which word?»
/// (`requestValueDialog`). Фрази локалізує `Mobile/Resources/{en,uk}.lproj/AppShortcuts.strings` (DI17; Siri
/// українською не працює — iU7, українські фрази видно в Швидких командах).
///
/// I7 (IOS_PLAN DI1, мінімальна iOS 16): без `shortTitle`/`systemImageName` — ці параметри `AppShortcut` є лише в
/// iOS 17, а `appShortcuts` система читає статично під час збирання (умовні гілки `#available` тут не годяться).
/// Вони впливали лише на плитку в застосунку «Швидкі команди»: там показується назва дії (`title`) і значок
/// застосунку. Фрази й самі дії працюють як раніше.
struct VocabShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AddToDictionaryIntent(),
            phrases: [
                "Add a word to \(.applicationName)",
                "Add to \(.applicationName)",
                "Translate with \(.applicationName)",
            ]
        )
        AppShortcut(
            intent: StartVoiceCaptureIntent(),
            phrases: [
                "Add a word by voice to \(.applicationName)",
                "Listen with \(.applicationName)",
                "Start \(.applicationName) voice input",
            ]
        )
    }
}
#endif
