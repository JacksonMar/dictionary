# IOS_ALL — звіт: iOS-тести з підписом (симулятор і iPad) і macOS-регресія, 2026-11-29

Гілка: `claude/nifty-turing-s5jq8o` (`13d9fba`). Усі команди `xcodebuild`/`xcrun` запускали з `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

## Підсумок

- Симулятор iPhone 18 Pro: **137 тестів, 0 падінь**, як і очікувалося. Збірка з підписом, тому Keychain-тести пройшли.
- macOS-регресія: **113 тестів, 0 падінь**, як і очікувалося.
- Фізичний iPad (додаткова перевірка, не входить у план): **137 тестів, 3 падіння**. Усі 3 падіння мають одну причину: шляхи `/var/…` і `/private/var/…` не збігаються під час порівняння рядків. На симуляторі цієї різниці немає.
- Помилок компіляції немає. Код не змінено.

## Версії

| Компонент | Версія |
|---|---|
| macOS | 27.2.1 (26B131) |
| Xcode | 27.2 (27B52) |
| Swift | 6.4.2 (swiftlang-6.4.2.1.9) |
| xcodegen | 2.46.0 |
| iOS Simulator runtime | iOS 27.2 (24B8117) |
| Симулятор | iPhone 18 Pro |
| Фізичний пристрій | iPad Pro (12.9-inch) (4th generation), iPad8,11, iPadOS 27.2.1 |
| Підпис | Personal Team `<TEAM_ID>`, Apple ID `<APPLE_ID>`, префікс bundle ID `com.ievgen.vocab` |

## Результати за кроками

| Крок | Команда | Результат |
|---|---|---|
| 1 | `git status`, `git pull` | Відстежуваних змін немає. Pull: 10 файлів, HEAD `13d9fba` |
| 2 | Створено `Config/Local.xcconfig` з `Config/Local.example.xcconfig` | `git status --porcelain Config/` порожній: git ігнорує файл |
| 3 | `xcodegen generate` | `Created project at …/VocabApp.xcodeproj` |
| 4 | `xcodebuild test -project VocabApp.xcodeproj -scheme VocabMobile -destination 'platform=iOS Simulator,name=iPhone 18 Pro'` | `** TEST SUCCEEDED **`, `Executed 137 tests, with 0 failures (0 unexpected)` |
| 4b | `xcodebuild test -project VocabApp.xcodeproj -scheme VocabMobile -destination 'platform=iOS,id=<iPad UDID>' -destination-timeout 180 -allowProvisioningUpdates` | `** TEST FAILED **`, `Executed 137 tests, with 3 failures (0 unexpected)` |
| 5 | `xcodebuild test -project VocabApp.xcodeproj -scheme VocabApp -destination 'platform=macOS' CODE_SIGN_IDENTITY=-` | `** TEST SUCCEEDED **`, `Executed 113 tests, with 0 failures (0 unexpected)` |

## Підготовка iPad

Перед кроком 4b iPad потребував 4 дій:

1. Спарювання з Mac: `xcrun devicectl manage pair`. До цього стан був `pairingState = unpaired`, і iPad не показував пункт Developer Mode.
2. Увімкнення Developer Mode. Перша спроба тестів завершилася помилкою `Developer Mode disabled`.
3. Довіра до сертифіката розробника: Settings → General → VPN & Device Management. Без цього: `The application could not be launched because the Developer App Certificate is not trusted.`
4. Xcode сам зареєстрував App ID і створив профіль (`-allowProvisioningUpdates`).

## Помилки дослівно

### Крок 4b (iPad): 3 падіння тестів

```
Mobile/Tests/ImportCoordinationTests.swift:106: error: -[VocabMobileTests.ImportCoordinationTests testCopyHappensInsideCoordinationWithinScopedAccess] : XCTAssertEqual failed: ("["start /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json", "coordinate-begin /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json", "copy /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json -> /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Staging/import-8E02C43F-2090-442D-ADDA-4CA86B2DA03F.json", "coordinate-end /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json", "stop /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json"]") is not equal to ("["start /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json", "coordinate-begin /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json", "copy /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json -> /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Staging/import-8E02C43F-2090-442D-ADDA-4CA86B2DA03F.json", "coordinate-end /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json", "stop /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-84395907-365B-4E2D-B033-A51C8F82EE39/Files/dictionary.json"]") - start → coordinate { copy } → stop
Mobile/Tests/ImportCoordinationTests.swift:145: error: -[VocabMobileTests.ImportCoordinationTests testCopyReadsFromURLCoordinatorHandsBack] : XCTAssertEqual failed: ("["start /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json", "coordinate-begin /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json", "copy /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-E41448DF-D116-48A1-A3BC-336340B9EA0D/Downloaded/dictionary.json -> /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Staging/import-05456CB6-7EBC-49C7-AAA3-06CC2355625A.json", "coordinate-end /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json", "stop /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json"]") is not equal to ("["start /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json", "coordinate-begin /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json", "copy /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-E41448DF-D116-48A1-A3BC-336340B9EA0D/Downloaded/dictionary.json -> /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Staging/import-05456CB6-7EBC-49C7-AAA3-06CC2355625A.json", "coordinate-end /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json", "stop /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-BEFC5A99-6E9C-4818-8812-8CCC65546C9A/Files/not-downloaded.json"]") - copy source is the URL from the coordinator; scoped access is for the picked URL
Mobile/Tests/MobileTransferTests.swift:365: error: -[VocabMobileTests.MobileTransferTests testImportCopiesSecurityScopedFileBeforeReading] : XCTAssertEqual failed: ("["start /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Files/dictionary.json", "copy /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Files/dictionary.json -> /private/var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Staging/import-FB768A9D-FAB3-4FE1-AC6C-9F6252D9B3FA.json", "stop /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Files/dictionary.json"]") is not equal to ("["start /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Files/dictionary.json", "copy /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Files/dictionary.json -> /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Staging/import-FB768A9D-FAB3-4FE1-AC6C-9F6252D9B3FA.json", "stop /var/mobile/Containers/Data/Application/0190CC70-6048-4310-BD6D-FBAABAF26ADB/tmp/VocabMobileTests-38E8C782-381A-4E78-9E29-6A7417FB998A/Files/dictionary.json"]")
```

Аналіз (код не змінено):

- В усіх 3 тестах відрізняється лише шлях призначення в події `copy … -> …`.
- Код записує в лог шлях `/private/var/mobile/…/Staging/import-….json`.
- Тест очікує `staged.standardizedFileURL.path`, тобто `/var/mobile/…`. На iOS `/var` є символьним посиланням на `/private/var`, і `standardizedFileURL` прибирає префікс `/private`.
- На симуляторі тимчасова папка лежить у `/Users/…`, тому ця різниця не виникає.
- Функціональна поведінка (порядок `start → coordinate → copy → stop`) у всіх 3 тестах правильна. Падіння показують, що тести порівнюють шляхи без однакової нормалізації.

### Крок 4b (iPad): повідомлення xcodebuild після тестів

Це повідомлення не впливає на результат тестів:

```
IDETestOperationsObserverDebug: Failure collecting diagnostics from devices: Process exited with error 72:
 xcrun: error: unable to find utility "devicectl", not a developer tool or in PATH
```

### Крок 5 (macOS): системні повідомлення в лозі

Тести не падають через ці повідомлення:

```
VocabApp[5686:202547] [Connection] Unable to get remoteObjectProxy, error: Error Domain=NSCocoaErrorDomain Code=4097 "connection to service named com.apple.linkd.autoShortcut" UserInfo={NSDebugDescription=connection to service named com.apple.linkd.autoShortcut}
VocabApp[5686:202555] [Connection] Unable to re-register with Process Instance Registry, error: Error Domain=NSCocoaErrorDomain Code=4097 "connection to service named com.apple.linkd.autoShortcut" UserInfo={NSDebugDescription=connection to service named com.apple.linkd.autoShortcut}
```

Кроки 1–4: помилок немає. Лог кроку 4 містив 1 рядок `warning:`. Текст цього рядка не збережено, бо тимчасовий лог видалено до написання звіту.
