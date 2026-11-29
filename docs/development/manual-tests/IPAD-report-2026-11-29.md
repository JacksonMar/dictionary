# IPAD_CHECK — проміжний звіт ручної перевірки на iPad, 2026-11-29

Гілка: `claude/nifty-turing-s5jq8o` (`fd65a0e`). Промпт: `IPAD_CHECK.md` §1. Усі команди `xcodebuild`/`xcrun`
запускали з `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

Статус: **проміжний**. Виконано автотести, установку і кроки 1–3 розділу 2. Кроки 4–15 відкладено. Їх
перевіримо пізніше й оновимо цей звіт.

## Підсумок

- Автотести на iPad: **137 тестів, 0 падінь**. Виправлення шляхів `/var` ↔ `/private/var` (`e78ab2b`) підтверджено.
- Застосунок разом із `VocabShare` і `VocabWidget` зібрано з підписом Personal Team і встановлено на iPad.
- Кроки 1–3: усе ✅, крім повторного додавання слова голосом. Картки «Already in the dictionary» не було.
- Код не змінено.

## Пристрій і версії

| Компонент | Версія |
|---|---|
| macOS | 27.2.1 (26B131) |
| Xcode | 27.2 (27B52) |
| xcodegen | 2.46.0 |
| Пристрій | iPad Pro (12.9-inch) (4th generation), iPad8,11, iPadOS 27.2.1 |
| Режим | iPhone-застосунок у режимі сумісності (`TARGETED_DEVICE_FAMILY = 1`) |
| Підпис | Personal Team `<TEAM_ID>`, Apple ID `<APPLE_ID>` |

## Крок 1. Підготовка

| Дія | Результат |
|---|---|
| `git status` | Відстежуваних змін немає |
| `git pull` | 9 файлів, HEAD `fd65a0e` (з `e78ab2b` і `IPAD_CHECK.md`) |
| `xcodegen generate` | `Created project at …/VocabApp.xcodeproj` |

## Крок 2. Автотести на iPad

Команда:

```
xcodebuild test -project VocabApp.xcodeproj -scheme VocabMobile -destination 'platform=iOS,id=<iPad UDID>' \
  -destination-timeout 180 -allowProvisioningUpdates
```

Результат: `** TEST SUCCEEDED **`, `Executed 137 tests, with 0 failures (0 unexpected) in 5.807 (5.902) seconds`.

Перед успішним запуском були 2 невдалі спроби. Обидві спричинив стан iPad, а не код:

1. iPadOS вимкнув Developer Mode. Після повторного вмикання з підтвердженням **Turn On** тести запустилися.
2. Під час перезавантаження iPad мав стан `unavailable`, тому `xcodebuild` не знайшов пристрій.

## Крок 3. Установка

`xcodebuild build … -configuration Debug -destination 'platform=iOS,id=<iPad UDID>' -allowProvisioningUpdates`
→ `** BUILD SUCCEEDED **`. Потім `xcrun devicectl device install app` установив застосунок без помилок.

Entitlement у підписаних бандлах:

| Бандл | `com.apple.security.application-groups` |
|---|---|
| `VocabMobile.app` | `group.<prefix>` |
| `VocabShare.appex` | `group.<prefix>` |
| `VocabWidget.appex` | немає |

## Розділ 2. Мінімальний набір

| # | Що | Результат | Коментар |
|---|---|---|---|
| 1 | Перший запуск, EN \| IT, мова UK | ✅ | IT зберігся після перезапуску. Українська вмикається одразу і зберігається після перезапуску. English повертається одразу. Порожній стан окремо не зафіксовано. Чи закрився аркуш Налаштувань — не зафіксовано |
| 2 | Ключ API | ✅ | Ключ збережено. Після перезапуску ключ на місці. Перевірку `UserDefaults` (K4) на пристрої не робили |
| 3 | Додати слово через Claude; дубль | ✅ / ❌ | `hello` голосом (EN) → додано, переклад правильний ✅. Повтор `hello` голосом → картки «Already in the dictionary» немає ❌. На Mac повідомлення про дубль теж не було. Чи з'явився другий запис — не перевірено |
| 4 | Редагувати, видалити, повтор pending | не перевірено | |
| 5 | Режим IT | не перевірено | |
| 6 | Голос | не перевірено | Дозволи на мікрофон і розпізнавання надано (голос працював у кроці 3) |
| 7 | `vocabapp://voice?lang=it` | не перевірено | |
| 8 | «Поділитися» з Safari | не перевірено | |
| 9 | Notes / Telegram | не перевірено | |
| 10 | Швидкі команди | не перевірено | |
| 11 | Siri | не перевірено | |
| 12 | Віджет | не перевірено | |
| 13 | Експорт / імпорт | не перевірено | |
| 14 | Імпорт з iCloud Drive | не перевірено | |
| 15 | AirDrop з Mac | не перевірено | |

Результати записано в: `I1a.md` (D1, D3), `I1b.md` (K2, K3, L1–L3), `I2b.md` (W1).

### Відкрите питання до кроку 3

Потрібно уточнити поведінку дубля, доданого голосом:

- чи з'являється другий запис у списку;
- що саме показує картка після «Add» (текст дослівно);
- чи надсилається запит до Claude (Console).

Очікування: `I2b.md` W2/W5/W7 і `I4.md` — картка «Already in the dictionary: …», **0** запитів.

## Розділ 3. Відкриті питання

| Питання | Відповідь |
|---|---|
| iU1 App Group з Personal Team | Частково: підпис з `group.<prefix>` пройшов, установка успішна. Роботу App Group (крок 8) не перевірено |
| iU2 Ліміт безкоштовних застосунків | Xcode не скаржився на ліміт. Установлено 1 застосунок з 2 розширеннями. Чи рахуються розширення — не з'ясовано |
| iU3 Віджет і App Intents без додаткових entitlement | Частково: збірка й установка без додаткових entitlement пройшли. Роботу (кроки 10–12) не перевірено |
| iU4 On-device розпізнавання | Не перевірено |
| iU5 «Add to Dictionary» при закритому застосунку | Не перевірено |
| iU6 Що передають Safari / Notes / Telegram | Не перевірено |
| iU7 Siri англійською з італійськими словами | Не перевірено |
| iU14 Озвучення одразу після запису | Не перевірено |

## Помилки й попередження дослівно

### Крок 2: невдалі спроби (стан iPad)

Примітка: UDID і ім'я пристрою в рядках нижче замінено на `<iPad UDID>` і `iPad`. Решта тексту дослівна.

```
{ platform:iOS, arch:arm64, id:<iPad UDID>, name:iPad, error:Developer Mode disabled To use iPad for development, enable Developer Mode in Settings → Privacy & Security. }
xcodebuild: error: Timed out waiting for all destinations matching the provided destination specifier to become available
```

```
xcodebuild: error: Unable to find a destination matching the provided destination specifier:
		{ platform:iOS, id:<iPad UDID> }
```

Успішний запуск: помилок і попереджень у лозі немає.

### Крок 3: збірка

```
appintentsmetadataprocessor[3592:73059] warning: Metadata extraction skipped, no AppIntents.framework dependency found
```
