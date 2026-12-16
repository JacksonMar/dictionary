**English** | [Українська](README.uk.md)

<p align="center">
  <img src="App/Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="128" alt="VocabApp icon">
</p>

# VocabApp

A macOS menu bar app (with an [iPhone companion](#iphone)) that builds your personal English–Ukrainian (and Italian) vocabulary from any app in two clicks.

**Start here:** [Install on a Mac](#installation) · [Set up](#first-launch-and-setup) · [iPhone and iPad](#iphone) ·
[Sync via Dropbox](#sync-via-dropbox) · [Privacy](#data-and-privacy) · [AI agents and scripts](AGENTS.md)

## Overview

Select a word or phrase anywhere on your Mac — Safari, Chrome, Notes, TextEdit, a PDF — right-click and choose
**Services → Add to Dictionary**. VocabApp asks Claude for the translation, pronunciation, part of speech and an
example sentence, saves the entry to a local dictionary and confirms with a system notification. The main window
lets you browse, search, edit and listen to your words.

## Features

| Area | What you get |
|------|--------------|
| Add from any app | A **Services** context-menu item (“Add to Dictionary”) works in any app that supports macOS Services; words can also be added manually. |
| Claude-powered entries | Ukrainian translations, IPA transcription, part of speech and an example sentence with translation. Translations and examples are tuned for software development and QA (e.g. `flaky` → “нестабільний”). |
| English and Italian | Every entry has an English and an Italian rendering, both with Ukrainian translations. An **EN \| IT** switch in the main window toggles between them. You can select an English *or* an Italian word — the language is detected automatically. |
| Token-efficient | One request per new word (both languages at once); existing entries are filled in with Italian in batches of 15; ready data is cached in the dictionary file and never re-requested automatically. Duplicates are detected in both languages without calling the API. |
| Dictionary window | Table view with search (word, lemma, translations; case- and diacritic-insensitive), sorting (newest, oldest, alphabetical) and pagination (20/25/30 per page). |
| Offline-friendly | Words added without a network or an API key wait in a pending queue and are processed automatically later; transient errors are retried, failed entries can be retried manually. |
| Export and import | Export to JSON; import with **Merge** or **Replace** (the current dictionary is backed up first). |
| Sync | Optional sync between Macs, iPhones and iPads [via your own Dropbox](#sync-via-dropbox), deletions included. |
| macOS integration | Menu bar app (no Dock icon), launch at login, text-to-speech for words and examples, light/dark/system theme. |
| Interface language | English or Ukrainian. |

## Requirements

| Requirement | Notes |
|-------------|-------|
| macOS 13 Ventura or later | |
| Xcode 15 or later | The full Xcode app is required; Command Line Tools alone are **not** enough. |
| [Homebrew](https://brew.sh) | Used to install XcodeGen. |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | Generates `VocabApp.xcodeproj` from `project.yml`. |
| Anthropic API key | Create one at [console.anthropic.com](https://console.anthropic.com/). |
| Git | To clone and update the repository. |

There are no third-party dependencies.

## Installation

```sh
git clone https://github.com/JacksonMar/dictionary.git VocabApp
cd VocabApp
brew install xcodegen
xcodegen generate
xcodebuild -project VocabApp.xcodeproj -scheme VocabApp -configuration Release -derivedDataPath build CODE_SIGN_IDENTITY=- build
osascript -e 'quit app "VocabApp"' 2>/dev/null; rm -rf /Applications/VocabApp.app
cp -R build/Build/Products/Release/VocabApp.app /Applications/
/System/Library/CoreServices/pbs -update
open /Applications/VocabApp.app
```

The app is signed locally with an ad-hoc signature (`CODE_SIGN_IDENTITY=-`); no Apple Developer account is
needed. Install it in `/Applications`: macOS registers Services and login items only for installed apps.

### Updating

```sh
cd VocabApp
git pull
xcodegen generate
xcodebuild -project VocabApp.xcodeproj -scheme VocabApp -configuration Release -derivedDataPath build CODE_SIGN_IDENTITY=- build
osascript -e 'quit app "VocabApp"' 2>/dev/null; rm -rf /Applications/VocabApp.app
cp -R build/Build/Products/Release/VocabApp.app /Applications/
/System/Library/CoreServices/pbs -update
open /Applications/VocabApp.app
```

Updating replaces only the app bundle. Your dictionary (`~/Library/Application Support/VocabApp`) and the API key
in the Keychain are never touched.

## First launch and setup

1. Open VocabApp. A book icon appears in the menu bar; there is no Dock icon or window — this is expected.
2. Allow notifications when prompted (you can change this later in System Settings → Notifications → VocabApp).
3. Menu bar icon → **Settings…** → enter your Anthropic API key → **Save Key**. The key is stored only in the
   macOS Keychain. The Claude model can be changed in the same window (default: `claude-haiku-5-5`).
4. Interface language: English by default. Change it in Settings → **Interface language / Мова інтерфейсу**; the
   change takes effect after a restart (use **Restart Now**).
5. Enable the service: **System Settings → Keyboard → Keyboard Shortcuts… → Services → Text** and make sure
   **Add to Dictionary** (or **Додати в словник**) is checked. You can also assign a keyboard shortcut there.
   The Services menu title follows the macOS system language, not the app's interface language.

## Usage

- **Add a word from any app:** select a word or phrase (up to 8 words / 120 characters) → right-click →
  **Services → Add to Dictionary**. A notification confirms the result, e.g. “Added: run — бігти, керувати”, or
  tells you the word is already in the dictionary. In some apps the item is only in the app menu → *Services*.
- **Browse:** menu bar → **Open Dictionary**. Search, sort and page through entries; double-click a row to edit;
  use the context menu to speak, retry or delete.
- **EN | IT switch:** in the toolbar of the main window. **IT** shows the Italian rendering of each entry (word,
  IPA, Ukrainian translations, Italian example). Search and alphabetical sorting follow the selected language.
- **Manual add:** the **+** button in the toolbar; fill in the fields yourself or use **Fill In with Claude**.
- **Pending and retry:** entries waiting for processing or failed are marked in the table; use **Retry** on a row,
  **Retry All** in the toolbar, or **Retry Pending** in the menu bar.

## Data and privacy

| Item | Location / behavior |
|------|---------------------|
| Dictionary | `~/Library/Application Support/VocabApp/dictionary.json` (JSON, `schemaVersion: 1`) |
| Backups | `~/Library/Application Support/VocabApp/Backups/` (the 10 most recent copies are kept) |
| API key | Only in the macOS Keychain (service `com.vocabapp.VocabApp`, account `anthropic-api-key`). Never written to code, logs, `UserDefaults`, the dictionary file or exports. |
| Dropbox access | Only if you connect sync: the refresh token is stored only in the Keychain. |
| Network | The selected word or phrase (with the prompt) is sent to the Anthropic API. If you connect sync, the dictionary is sent to your Dropbox. Nothing else leaves your Mac. |

Keep your Anthropic API key, the Dropbox login code and your `dictionary.json` private. Do not put them in a public
issue. The app has no analytics, no advertising and no third-party libraries. The dictionary file, the backups and the
Dropbox file are not encrypted by the app.

## For AI agents and scripts

VocabApp has no command-line tool and no HTTP API. An agent can read the dictionary file, prepare an import file or
use the Shortcuts action on iPhone. The file format, the safe rules and the developer commands are in
[AGENTS.md](AGENTS.md).

Example request for your AI assistant: “Read AGENTS.md in this repository. Create a VocabApp import file with these
words: …”. Then import the file: Settings → **Import…** → **Merge**.

## Moving to another Mac

1. On the old Mac: Settings → **Transfer** → **Export…** and save the JSON file.
2. Copy the file to the new Mac and install VocabApp there.
3. On the new Mac: Settings → **Import…** → choose the file and a mode:

| Mode | Behavior |
|------|----------|
| **Merge** (default) | New entries are added; if a word already exists, the more recently changed entry wins. |
| **Replace…** | The current dictionary is replaced by the file after confirmation; it is first saved to `~/Library/Application Support/VocabApp/Backups/`. |

An invalid file never changes the dictionary. The API key is **not** exported — enter it again in Settings on the
new Mac; pending words are then processed automatically.

## Sync via Dropbox

Sync is optional. It keeps one dictionary on all your Macs, iPhones and iPads, deletions included. Each user creates
their own free Dropbox app; VocabApp has no server.

**Before you start:** install the current VocabApp version on **all** devices. An older version erases the deletion
marks, and deleted words come back.

### Create the Dropbox app (once)

1. Open the [Dropbox App Console](https://www.dropbox.com/developers/apps) and choose **Create app**.
2. Choose **Scoped access**, then **App folder**. Enter any unique name and create the app.
3. On the **Permissions** tab enable `account_info.read`, `files.content.read` and `files.content.write`. Choose
   **Submit**.
4. On the **Settings** tab copy the **App key**. Do not copy the App secret: VocabApp does not need it.

If you change the permissions later, connect each device again.

### Connect a device

Do these steps on each device, with the same App key and the same dictionary name.

1. Open Settings → **Sync (Dropbox)**. Paste the **App key** and choose **Connect**.
2. Allow access on the Dropbox page. Dropbox shows a code.
3. Copy the code, return to VocabApp, paste it and choose **Confirm**.
4. If both dictionaries already have words, choose **Merge** or **Take from Dropbox**. VocabApp first saves the current
   dictionary to Backups.

### How it works

| Topic | Behavior |
|-------|----------|
| When | At launch, about 3 seconds after a change, every 10 minutes while the app is running, and with **Sync now**. The Mac also syncs when you open the dictionary window or the network returns; the iPhone and iPad when you open or leave the app. |
| Conflicts | If the same word changes on two devices before they sync, the later change wins. Keep the automatic date and time on. |
| Pending words | Only translated words are sent. A word that is already translated on another device needs no new Claude request. |
| Import with **Replace…** | The replacement applies to all connected devices. |
| File | `Apps/<your app name>/<dictionary name>.json` in your Dropbox (by default `dictionary.json`). Dropbox keeps its previous versions. |
| Disconnect | Words stay on the device and in Dropbox. Disconnect before you delete the app. |

## Uninstall

If you use Dropbox sync, first choose Settings → **Sync (Dropbox)** → **Disconnect**. This revokes the access of this Mac.

```sh
osascript -e 'quit app "VocabApp"' 2>/dev/null
rm -rf /Applications/VocabApp.app
# Optional: delete your dictionary and backups
rm -rf ~/Library/Application\ Support/VocabApp
# Optional: delete the API key from the Keychain
security delete-generic-password -s com.vocabapp.VocabApp -a anthropic-api-key
# Optional: delete the Dropbox token if you did not disconnect
security delete-generic-password -s com.vocabapp.VocabApp -a dropbox-refresh-token
```

If launch at login was enabled, turn it off in Settings before uninstalling, or remove VocabApp in
System Settings → General → Login Items.

## Troubleshooting

| Problem | Solution |
|---------|----------|
| “Add to Dictionary” is not in the Services menu | Make sure the app is in `/Applications` and has been launched once. Run `/System/Library/CoreServices/pbs -flush` and `/System/Library/CoreServices/pbs -update`, enable the item in System Settings → Keyboard → Keyboard Shortcuts… → Services → Text, and restart the app where you select text. If it is still missing, log out and log back in. |
| macOS refuses to open the app (Gatekeeper) | Happens when the `.app` was copied from another computer: `xattr -dr com.apple.quarantine /Applications/VocabApp.app`, or right-click the app → Open. |
| Keychain asks for access after a rebuild | Each ad-hoc build has a new signature. Click **Always Allow**, or re-enter the key in Settings. |
| No notifications | Check System Settings → Notifications → VocabApp. The last result is also shown in the menu bar menu. |
| No speech | Add an English or Italian voice: System Settings → Accessibility → Spoken Content → System Voice → Manage Voices. |
| `swift test` fails with `unable to resolve module dependency: 'XCTest'` | Install the full Xcode and run `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`. |

Logs (the API key is never logged):
`log show --last 30m --predicate 'subsystem == "com.vocabapp.VocabApp"' --info`

## iPhone

VocabApp also has an iPhone app (iOS 16+) that works with the same dictionary format. It is installed from Xcode on
your Mac — there is no App Store build. A free Apple ID is enough.

### Requirements

| Requirement | Notes |
|-------------|-------|
| Mac with Xcode 16 or later | The full Xcode app, plus [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). |
| iPhone with iOS 16 or later (iPhone 8 or newer) | A USB cable for the first install. |
| Apple ID | A free Apple ID (Personal Team) works; a paid developer account is optional. |
| Anthropic API key | The same kind of key as on the Mac; it is entered on the iPhone separately. |

### Signing setup (once)

Your Team ID and bundle prefix live only in `Config/Local.xcconfig`, which is in `.gitignore` — **never commit it**.

1. `cp Config/Local.example.xcconfig Config/Local.xcconfig`
2. Find your Team ID: Xcode → Settings → Accounts → add your Apple ID (a “Personal Team” appears). Open
   `VocabApp.xcodeproj` → target **VocabMobile** → Signing & Capabilities → choose the team, then Build Settings →
   `DEVELOPMENT_TEAM` and copy the 10-character value.
3. In `Config/Local.xcconfig` set `VOCAB_DEVELOPMENT_TEAM` to that value and `VOCAB_BUNDLE_ID_PREFIX` to a unique
   prefix of your own, e.g. `com.<your-nickname>.vocab` (bundle IDs are global; a free account can register only a
   few new App IDs per week, so do not change the prefix without a reason).
4. `xcodegen generate`

The comments in `Config/Local.example.xcconfig` describe the same steps.

### Install

1. On the iPhone: Settings → Privacy & Security → **Developer Mode** → on (the iPhone restarts).
2. Connect the iPhone, open `VocabApp.xcodeproj`, choose the **VocabMobile** scheme and your iPhone, press **Run**.
3. The first time: on the iPhone open Settings → General → VPN & Device Management → your developer certificate →
   **Trust**, then start VocabApp.
4. In VocabApp → ⚙︎ Settings enter your Anthropic API key.

#### iPhone with iOS 16 and Xcode 27

Xcode 27 does not show an iPhone with iOS 16 (checked on an iPhone 8 Plus, iOS 16.7) in its device list, so **Run** is
not available. Build an `.ipa` file and install it with a sideloading tool, for example
[Sideloadly](https://sideloadly.io):

```sh
xcodebuild -project VocabApp.xcodeproj -scheme VocabMobile -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/ios build
rm -rf build/ipa && mkdir -p build/ipa/Payload
cp -R build/ios/Build/Products/Release-iphoneos/VocabMobile.app build/ipa/Payload/
(cd build/ipa && zip -qry ../VocabMobile.ipa Payload)
```

Connect the iPhone, open `build/VocabMobile.ipa` in the tool and sign it with your Apple ID.

- A sideloading tool is third-party software and needs your Apple ID. Use one only if you trust it.
- For an update, use the same Apple ID and do not delete the old app. Then your words stay.
- **Share** may not work in an app that is installed this way.

**Every 7 days** (free Apple ID) the app stops launching until it is signed again: connect the iPhone and press **Run**
in Xcode again (or repeat the sideload). Your dictionary is kept as long as you do not delete the app. Before deleting or reinstalling, export
the dictionary first (see below).

### Features on the iPhone

| Feature | How |
|---------|-----|
| Dictionary | List with search, sorting, **EN \| IT** switch, details, editing, text-to-speech; pull down to retry pending words. |
| Voice input | Microphone button → speak an English or Italian word (**EN \| IT** switch); the recognized word is always shown for confirmation — nothing is added until you tap **Add**. |
| Share | Select a word in Safari, Mail, Notes… → **Share** → **VocabApp**; the word is added the next time you open the app. |
| Siri and Shortcuts | “Add a word to VocabApp”, “Add a word by voice to VocabApp” (Siri phrases are English only); both actions are also in the Shortcuts app and can be put on the Action Button. |
| Widget | “Add by Voice” on the Home Screen or Lock Screen opens voice input and starts listening. |

Token use is the same as on the Mac: one request per new word, none for a duplicate.

### Sync and file transfer

For automatic sync with the Mac, use [Dropbox](#sync-via-dropbox). iOS does not sync while the app is closed.

Without Dropbox, move the file manually (`dictionary.json`, the same format on both devices).

- **Mac → iPhone:** on the Mac, Settings → **Export…**; send the file via AirDrop (it goes to Files → Downloads) or
  put it in iCloud Drive. On the iPhone: ⚙︎ Settings → **Transfer as a file** → **Import from Files…** → choose the file →
  **Merge** or **Replace…**.
- **iPhone → Mac:** ⚙︎ Settings → **Export to Files…** saves the file in Files. To send it via **AirDrop**, save it to
  Files first, then open it in Files and tap **Share** → AirDrop. On the Mac: Settings → **Import…**.

| Mode | Behavior |
|------|----------|
| **Merge** (default) | New entries are added; if a word exists on both devices, the more recently changed entry wins. Italian versions are combined. |
| **Replace…** | After confirmation the dictionary is replaced by the file; the current one is first saved to Backups. |

**A file does not transfer deletions:** a word deleted on one device comes back after a Merge from the other. To remove words
everywhere, delete them on one device and use **Replace…** on the other. Pending words in an imported file are
translated after the import (one request per word). An invalid file never changes the dictionary.

### API key and data on the iPhone

The API key is stored only in the iPhone Keychain of VocabApp — it is not exported and not shared with the Mac; enter
it on each device. The dictionary and backups are in the app container (`Library/Application Support/VocabApp`; the
exact path is shown in ⚙︎ Settings) and are deleted together with the app. For voice input, Apple may process the audio
on its servers if the iPhone has no offline speech model for the language.

### iPhone troubleshooting

| Problem | Solution |
|---------|----------|
| Xcode: “No profiles…” / signing errors | Check `VOCAB_DEVELOPMENT_TEAM` and that the prefix is unique, run `xcodegen generate` again. The team chosen in Xcode is lost on regeneration — keep it in `Config/Local.xcconfig`. |
| “Untrusted Developer” on launch | Settings → General → VPN & Device Management → trust the certificate. |
| The app stopped opening after a week | The free profile expired: connect the iPhone and press **Run** in Xcode (data is kept). |
| VocabApp is missing in the Share sheet, or Share says the shared folder is not available | The App Group is not available for your signing team. Use the Shortcuts fallback: create a shortcut “Receive text from Share Sheet → Add to Dictionary (VocabApp)” and share to that shortcut instead. |
| Voice: the Italian word is recognized poorly | Correct it in the text field before tapping **Add**; without a network Italian may be unavailable if on-device recognition is not installed. |
| Siri does not understand | Siri phrases work in English; use the Shortcuts app for other languages. |

## Development

```
Package.swift          VocabCore Swift package (Foundation only; builds on macOS and Linux)
project.yml            XcodeGen project description
Sources/VocabCore/     Core: model, storage, Claude API client, queue, import/export, localization
Tests/VocabCoreTests/  Core tests
App/                   macOS app: SwiftUI/AppKit UI, Services provider, Keychain, notifications
App/Tests/             App tests (macOS only)
Mobile/                iPhone app (SwiftUI, iOS 16+): voice input, App Intents, transfer; Mobile/Tests — iOS tests
Extensions/            iPhone Share extension and widget
Config/                Signing settings (Local.example.xcconfig → your gitignored Local.xcconfig)
AGENTS.md              Guide for AI agents: data format, commands, rules
docs/development/      Architecture, requirements, progress and manual test checklists
```

```sh
# Core tests (macOS with full Xcode, or Linux via Docker)
swift test
docker run --rm -v "$PWD":/w -w /w swift:6.0-noble swift test

# App tests (macOS)
xcodegen generate && xcodebuild test -project VocabApp.xcodeproj -scheme VocabApp \
  -destination 'platform=macOS' -derivedDataPath build CODE_SIGN_IDENTITY=-

# iPhone app tests (simulator)
xcodebuild test -project VocabApp.xcodeproj -scheme VocabMobile \
  -destination 'platform=iOS Simulator,name=iPhone 16'   # or any available iPhone simulator
```

Tests make no network requests and never touch your real dictionary. Contributor documentation lives in
[`docs/development/`](docs/development/).

## License

[MIT](LICENSE)
