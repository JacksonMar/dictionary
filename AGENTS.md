# VocabApp: guide for AI agents and scripts

VocabApp is a personal English–Ukrainian–Italian dictionary for macOS, iPhone and iPad. This file tells an agent how
to **use** the dictionary data and how to **change** the code. For people: [README.md](README.md) ·
[README.uk.md](README.uk.md).

## Quick facts

| Topic | Fact |
|-------|------|
| Type | Native Swift apps: macOS 13+ (menu bar) and iOS 16+. No server, no command-line tool, no HTTP API. |
| Translations | The app calls the Anthropic API with the user's own key. One request for each new word. |
| Data | One local JSON file, `schemaVersion: 1`. Optional sync through the user's own Dropbox app. |
| Dependencies | None from third parties. XcodeGen generates the Xcode project. |
| License | [MIT](LICENSE) |

## Use the dictionary

| Goal | How |
|------|-----|
| Read words on a Mac | Read `~/Library/Application Support/VocabApp/dictionary.json`. |
| Add many words | Create an import file (see below). The user imports it: Settings → **Import…** → **Merge**. |
| Add one word on iPhone | Shortcuts action **Add to Dictionary** (parameters: Word, Language). |
| Open the add sheet on iPhone | `vocabapp://add`, or `vocabapp://voice?lang=en` (`en` or `it`) for voice input. |

Rules:

1. **Never write to `dictionary.json` directly.** The running app keeps the data in memory and overwrites the file.
2. Use **Merge**, not **Replace…**. Replace removes every word that is not in the file. With sync on, it does this on
   all devices.
3. Do not ask the user for the Anthropic API key, the Dropbox code or a token. The user enters them only in the app.
4. The dictionary is personal data. Do not send it to other services without permission from the user.

### Import file

The file is UTF-8 JSON. This example has one complete entry and one word that the app will translate itself:

```json
{
  "schemaVersion": 1,
  "entries": [
    {
      "id": "6F9C1C9E-3B7B-4B0E-9B62-0D7C6C1B7A11",
      "languagePair": "en-uk",
      "word": "flaky",
      "partOfSpeech": "adjective",
      "transcription": "/ˈfleɪki/",
      "translations": ["нестабільний", "ненадійний"],
      "example": {
        "source": "This test is flaky.",
        "translation": "Цей тест нестабільний."
      },
      "status": "ready",
      "createdAt": "2026-01-15T10:00:00Z",
      "updatedAt": "2026-01-15T10:00:00Z"
    },
    {
      "id": "0B0C1B52-5C0D-4B43-8C8F-3C6B0E1D2F22",
      "languagePair": "en-uk",
      "word": "rollback",
      "translations": [],
      "status": "pending",
      "createdAt": "2026-01-15T10:00:00Z",
      "updatedAt": "2026-01-15T10:00:00Z"
    }
  ]
}
```

| Field | Required | Rule |
|-------|----------|------|
| `id` | yes | A new UUID for each new entry. |
| `languagePair` | yes | Use `en-uk`. |
| `word` | yes | Not empty. |
| `translations` | yes | Array of strings. At least one for `ready`; `[]` for `pending`. |
| `status` | yes | `ready` (complete) or `pending` (Claude fills it in; costs one request). `failed` is for the app only. |
| `createdAt`, `updatedAt` | yes | ISO 8601, UTC. Use the current time. If a word exists already, the later `updatedAt` wins. |
| `lemma`, `partOfSpeech`, `transcription`, `example` | no | Leave out a field that you do not know. `example` needs `source` and `translation`. |
| `variants` | no | Italian version. Leave it out: the app fills it in. |

An invalid entry is skipped, and the report shows the reason. An invalid file changes nothing.

## Change the code

| Path | Content |
|------|---------|
| `Sources/VocabCore/` | Core: model, storage, Claude client, queue, sync, import and export, texts. Must build on Linux. |
| `App/` | macOS app and its tests |
| `Mobile/` | iPhone and iPad app and its tests |
| `Extensions/` | iPhone Share extension and widget |
| `project.yml` | Xcode project description. `VocabApp.xcodeproj` is generated and not in git. |
| `docs/development/` | `ARCHITECTURE.md` (design), `SYNC_PLAN.md` (sync rules), `PROGRESS.md` (history); in Ukrainian |

### Commands

```sh
# Core tests (fastest check)
swift test

# The same tests on Linux
docker run --rm -v "$PWD":/w -w /w swift:6.0-noble swift test

# After you add, move or delete a file in App, Mobile or Extensions
xcodegen generate

# macOS app tests
xcodebuild test -project VocabApp.xcodeproj -scheme VocabApp -destination 'platform=macOS' \
  -derivedDataPath build CODE_SIGN_IDENTITY=-

# iOS app tests (use a simulator from `xcrun simctl list devices available`)
xcodebuild test -project VocabApp.xcodeproj -scheme VocabMobile \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

If `swift test` cannot find `XCTest`, set `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
Tests use fake services: they need no API key and no Dropbox account.

### Rules

1. `VocabCore` imports only Foundation. Put Apple frameworks in `App/` or `Mobile/`.
2. Do not add third-party dependencies.
3. Put every user-visible text in `L10n` in **both** languages (`L10nEnglish.swift`, `L10nUkrainian.swift`).
4. Guard API newer than iOS 16 or macOS 13 with `#available`.
5. A file from `App/Sources` that iOS also uses must be listed in `project.yml` under `VocabMobile`.
6. Never log words, translations, keys, tokens or login codes. Log only identifiers, counts and statuses.
7. Keep secrets only in the Keychain. Create network transports with `URLSessionTransport.secure()`.
8. Do not weaken a test to make it pass.
9. Never commit `Config/Local.xcconfig`, a real `dictionary.json`, keys or tokens.
10. If you change behavior, update both README files and this file.

### Before you finish

- [ ] `swift test` passes.
- [ ] The macOS and iOS tests pass if you changed `App/`, `Mobile/` or shared files.
- [ ] `git status` shows no personal files.
