import Foundation
import XCTest

/// I7 (IOS_PLAN DI1) — Linux-side checks that the iOS targets really support iOS 16 (iPhone 8 / 8 Plus / X end on
/// iOS 16.7). The iOS targets cannot be built on Linux, so these tests read the repository sources:
/// - deployment targets: `project.yml` iOS "16.0" (no per-target overrides), `Package.swift` `.iOS(.v16)`;
/// - no iOS 17+ API in `Mobile/Sources`, `Extensions/*/Sources`, `Sources/VocabCore` and the `App/Sources` files
///   that `project.yml` compiles into `VocabMobile`, outside an
///   `if #available(iOS 17…)` branch / `@available(iOS 17…)` declaration (a quote- and comment-aware scan);
/// - raw `.onChange(` only inside `Compatibility.swift` (everything else goes through `onChangeCompat`);
/// - `AppShortcut` without the iOS 17-only `shortTitle:` / `systemImageName:` (cannot be `#available`-gated);
/// - the iOS 16 fallbacks keep the iOS 17 semantics: `onChangeCompat` runs the initial action once per view identity,
///   `SceneActivationModifier` sits after `.id(_:)` with `initial: true`, the microphone-permission continuation
///   resumes exactly once, and both microphone-status `switch`es map the same cases to the same statuses.
/// On-device behaviour (iPhone 8 Plus, iOS 16.7) — `docs/development/manual-tests/I7.md`.
final class MobileI7CompatibilityTests: XCTestCase {
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func url(_ relativePath: String) -> URL {
        repositoryRoot.appendingPathComponent(relativePath)
    }

    private func source(_ relativePath: String) throws -> String {
        try String(contentsOf: Self.url(relativePath), encoding: .utf8)
    }

    /// Single `.swift` files that `project.yml` adds to iOS targets by path (`- App/Sources/….swift` list items:
    /// `KeychainSecretStore`, `OSLogSink`, `SpeechService`, `RenderingLanguageTexts` in `VocabMobile`). The macOS
    /// target lists `App/Sources` inline (`sources: [App/Sources, …]`), so every such list item is iOS-compiled.
    private func projectYmlSharedAppFiles() throws -> [String] {
        let yml = try source("project.yml")
        var files: [String] = []
        for line in yml.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- App/") else { continue }
            let path = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if path.hasSuffix(".swift") { files.append(path) }
        }
        return files
    }

    /// Every `.swift` file (recursively) under the iOS-compiled source roots, plus the shared `App/Sources` files
    /// from `project.yml`, as repository-relative paths.
    private func iOSSwiftFiles() throws -> [String] {
        var roots = ["Mobile/Sources", "Sources/VocabCore"]
        let extensions = try FileManager.default.contentsOfDirectory(atPath: Self.url("Extensions").path).sorted()
        roots += extensions.map { "Extensions/\($0)/Sources" }
            .filter { FileManager.default.fileExists(atPath: Self.url($0).path) }
        var files: [String] = []
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(atPath: Self.url(root).path) else {
                XCTFail("cannot enumerate \(root)")
                continue
            }
            while let relative = enumerator.nextObject() as? String {
                if relative.hasSuffix(".swift") { files.append(root + "/" + relative) }
            }
        }
        let shared = try projectYmlSharedAppFiles()
        XCTAssertGreaterThanOrEqual(shared.count, 4, "project.yml shared App/Sources files: \(shared)")
        for file in shared {
            XCTAssertTrue(FileManager.default.fileExists(atPath: Self.url(file).path), "project.yml lists missing \(file)")
        }
        files += shared
        return Array(Set(files)).sorted()
    }

    // MARK: - Source stripping

    /// The source with comments and string-literal contents replaced by spaces (newlines kept, so line numbers and
    /// brace structure of the code stay intact). Handles `//`, nested `/* */`, `"…"` with escapes, `"""…"""` and
    /// raw `#"…"#` / `#"""…"""#`. Interpolations are blanked with their literal (no forbidden API is expected there).
    static func codeOnly(_ text: String) -> String {
        let s = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        func blank(_ c: Unicode.Scalar) { out.append(c == "\n" ? "\n" : " ") }
        func at(_ k: Int, _ str: String) -> Bool {
            let chars = Array(str.unicodeScalars)
            guard k + chars.count <= s.count else { return false }
            return Array(s[k..<(k + chars.count)]) == chars
        }
        while i < s.count {
            if at(i, "//") {
                while i < s.count, s[i] != "\n" { blank(s[i]); i += 1 }
            } else if at(i, "/*") {
                var depth = 0
                repeat {
                    if at(i, "/*") { depth += 1; blank(s[i]); blank(s[i + 1]); i += 2 }
                    else if at(i, "*/") { depth -= 1; blank(s[i]); blank(s[i + 1]); i += 2 }
                    else { blank(s[i]); i += 1 }
                } while i < s.count && depth > 0
            } else if s[i] == "#" || s[i] == "\"" {
                var hashes = 0
                var k = i
                while k < s.count, s[k] == "#" { hashes += 1; k += 1 }
                guard k < s.count, s[k] == "\"" else {
                    out.append(s[i]); i += 1
                    continue
                }
                let multiline = at(k, "\"\"\"")
                let delimiter = (multiline ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
                out.append(contentsOf: String(repeating: " ", count: k - i).unicodeScalars)
                i = k + (multiline ? 3 : 1)
                out.append(contentsOf: String(repeating: " ", count: multiline ? 3 : 1).unicodeScalars)
                while i < s.count {
                    if hashes == 0, s[i] == "\\", i + 1 < s.count { blank(s[i]); blank(s[i + 1]); i += 2; continue }
                    if at(i, delimiter) {
                        out.append(contentsOf: String(repeating: " ", count: delimiter.unicodeScalars.count).unicodeScalars)
                        i += delimiter.unicodeScalars.count
                        break
                    }
                    blank(s[i]); i += 1
                }
            } else {
                out.append(s[i]); i += 1
            }
        }
        return String(out)
    }

    /// Ranges of `code` (already stripped) inside a block whose `{` is the first one after `#available(iOS 17…)` /
    /// `@available(iOS 17…)` (or a later major version): the `if #available` body (its `else` branch excluded) or
    /// the body of a declaration marked `@available(iOS 17…)`.
    static func gatedRanges(_ code: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        // Stack of (isGateOpener, openIndex).
        var stack: [(Bool, String.Index)] = []
        var pendingGate = false
        var index = code.startIndex
        let gatePattern = try! NSRegularExpression( // swiftlint:disable:this force_try
            pattern: #"(#available|@available)\(\s*iOS\s+(1[7-9]|[2-9]\d)"#
        )
        let gateStarts: Set<String.Index> = Set(
            gatePattern.matches(in: code, range: NSRange(code.startIndex..<code.endIndex, in: code))
                .compactMap { Range($0.range, in: code)?.lowerBound }
        )
        while index < code.endIndex {
            if gateStarts.contains(index) { pendingGate = true }
            let c = code[index]
            if c == "{" {
                stack.append((pendingGate, index))
                pendingGate = false
            } else if c == "}" {
                if let (isGate, open) = stack.popLast(), isGate {
                    ranges.append(open..<index)
                }
            }
            index = code.index(after: index)
        }
        return ranges
    }

    private struct Violation: CustomStringConvertible {
        let file: String
        let line: Int
        let token: String
        var description: String { "\(file):\(line): \(token)" }
    }

    /// Occurrences of any of `patterns` in `relativePath` outside an iOS 17 gate.
    private func ungated(_ patterns: [String], in relativePath: String, text: String) -> [Violation] {
        let code = Self.codeOnly(text)
        let gated = Self.gatedRanges(code)
        let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
        var violations: [Violation] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
                XCTFail("bad regex \(pattern)")
                continue
            }
            for match in regex.matches(in: code, range: nsRange) {
                guard let range = Range(match.range, in: code) else { continue }
                if gated.contains(where: { $0.contains(range.lowerBound) }) { continue }
                let line = code[code.startIndex..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                violations.append(Violation(file: relativePath, line: line, token: String(code[range])))
            }
        }
        return violations
    }

    private func ungated(_ pattern: String, in relativePath: String, text: String) -> [Violation] {
        ungated([pattern], in: relativePath, text: text)
    }

    /// iOS 17+ (or later) APIs that must not be reached on iOS 16 — regexes over code (comments/literals stripped).
    static let iOS17OnlyPatterns: [String] = [
        #"\bContentUnavailableView\b"#,
        #"\.topBarLeading\b"#,
        #"\.topBarTrailing\b"#,
        #"\bAVAudioApplication\b"#,
        #"\.containerBackground\s*\("#,
        #"\.contentMarginsDisabled\s*\("#,
        #"\.onChange\s*\(\s*of:[^\n]*\binitial\s*:"#,
        // Two-parameter `onChange` action `{ (old, new) in` / `{ old, new in` — iOS 17.
        #"\.onChange\s*\(\s*of:[^\n{]*\)\s*\{\s*\(?\s*[\w]+(\s*:\s*[\w.<>\[\]?]+)?\s*,\s*[\w]+(\s*:\s*[\w.<>\[\]?]+)?\s*\)?\s*in\b"#,
        #"\bnavigationDestination\s*\(\s*item\s*:"#,
        #"@Observable\b"#,
        #"@Bindable\b"#,
        #"@Environment\(\s*[A-Z]\w*\.self\s*\)"#,
        #"^\s*import\s+(Observation|SwiftData|TipKit)\b"#,
        #"\bwithDiscardingTaskGroup\b"#,
        #"\bwithThrowingDiscardingTaskGroup\b"#,
        #"\.sensoryFeedback\s*\("#,
        #"\.symbolEffect\s*\("#,
        #"\.scrollPosition\s*\("#,
        #"\.scrollTargetBehavior\s*\("#,
        #"\.scrollTargetLayout\s*\("#,
        #"\.contentMargins\s*\("#,
        #"\.inspector\s*\("#,
        #"\.containerRelativeFrame\s*\("#,
        #"\.safeAreaPadding\s*\("#,
        #"\.defaultScrollAnchor\s*\("#,
        #"\.scrollClipDisabled\s*\("#,
        #"\.listSectionSpacing\s*\("#,
        #"\.geometryGroup\s*\("#,
        #"\.typesettingLanguage\s*\("#,
        #"\.onKeyPress\s*\("#,
        #"\.toolbar\s*\(\s*removing\s*:"#,
        #"\.searchable\s*\([^\n]*\bisPresented\s*:"#,
        #"\bAppIntentConfiguration\b"#,
        #"\bButton\s*\(\s*intent\s*:"#,
        #"\bToggle\s*\([^\n]*\bintent\s*:"#,
        #"\bshortcutTileColor\b"#,
        #"\bControlWidget\w*\b"#,
        #"\bUIContentUnavailableConfiguration\b"#,
        #"\bregisterForTraitChanges\b"#,
        #"\bimport\s+Synchronization\b"#,
    ]

    // MARK: - Deployment targets

    func testProjectYmlTargetsIOS16Everywhere() throws {
        let project = try source("project.yml")
        let regex = try NSRegularExpression(pattern: #"deploymentTarget:\s*\{\s*macOS:\s*"13\.0",\s*iOS:\s*"16\.0"\s*\}"#)
        XCTAssertEqual(
            regex.numberOfMatches(in: project, range: NSRange(project.startIndex..<project.endIndex, in: project)), 1,
            "project.yml options.deploymentTarget must be { macOS: \"13.0\", iOS: \"16.0\" }"
        )
        // Exactly one deployment-target declaration: no target re-raises iOS to 17 on its own.
        XCTAssertEqual(project.components(separatedBy: "deploymentTarget").count - 1, 1,
                       "per-target deploymentTarget overrides are not expected")
        XCTAssertFalse(project.contains("IPHONEOS_DEPLOYMENT_TARGET"), "no per-target IPHONEOS_DEPLOYMENT_TARGET")
        XCTAssertFalse(project.contains(#"iOS: "17"#), "iOS 17 deployment target left in project.yml")
    }

    func testPackageSwiftTargetsIOS16() throws {
        let package = Self.codeOnly(try source("Package.swift"))
        let manifest = try source("Package.swift")
        XCTAssertTrue(manifest.contains("platforms: [.macOS(.v13), .iOS(.v16)]"),
                      "Package.swift platforms must be [.macOS(.v13), .iOS(.v16)]")
        XCTAssertFalse(package.contains(".iOS(.v17)"))
        XCTAssertFalse(package.contains(".iOS(.v18)"))
    }

    // MARK: - No ungated iOS 17 API

    func testNoUngatedIOS17APIsInIOSSources() throws {
        let files = try iOSSwiftFiles()
        // Sanity: the scan sees the app, both extensions, the core and the shared App/Sources files.
        for expected in ["Mobile/Sources/Views/Compatibility.swift", "Mobile/Sources/VocabMobileApp.swift",
                         "Extensions/Widget/Sources/VoiceCaptureWidget.swift", "Extensions/Share/Sources/ShareView.swift",
                         "Sources/VocabCore/Languages/Italian.swift", "App/Sources/Platform/KeychainSecretStore.swift",
                         "App/Sources/Platform/OSLogSink.swift", "App/Sources/Platform/SpeechService.swift",
                         "App/Sources/Views/RenderingLanguageTexts.swift"] {
            XCTAssertTrue(files.contains(expected), "scan misses \(expected)")
        }
        var violations: [Violation] = []
        for file in files {
            violations += ungated(Self.iOS17OnlyPatterns, in: file, text: try source(file))
        }
        XCTAssertEqual(violations.map(\.description), [],
                       "iOS 17+ API outside `if #available(iOS 17.0, *)` — use Compatibility.swift wrappers")
    }

    func testRawOnChangeOnlyInCompatibilityFile() throws {
        var offenders: [String] = []
        for file in try iOSSwiftFiles() where !file.hasSuffix("/Views/Compatibility.swift") {
            let code = Self.codeOnly(try source(file))
            if code.range(of: #"\.onChange\s*\("#, options: .regularExpression) != nil {
                offenders.append(file)
            }
        }
        XCTAssertEqual(offenders, [], "use onChangeCompat(of:initial:_:) instead of raw onChange (I7)")
        // The wrappers are actually used where the iOS 17 forms were.
        let sheet = Self.codeOnly(try source("Mobile/Sources/Views/AddWordSheet.swift"))
        XCTAssertTrue(sheet.contains(".onChangeCompat(of: router.route, initial: true)"))
        XCTAssertTrue(sheet.contains(".onChangeCompat(of: voice.phase)"))
    }

    func testAppShortcutsAvoidIOS17OnlyParameters() throws {
        let shortcuts = Self.codeOnly(try source("Mobile/Sources/Intents/VocabShortcuts.swift"))
        XCTAssertEqual(shortcuts.components(separatedBy: "AppShortcut(").count - 1, 2, "two App Shortcuts expected")
        // `appShortcuts` is read statically at build time — `#available` cannot gate these iOS 17-only arguments.
        XCTAssertFalse(shortcuts.contains("shortTitle:"))
        XCTAssertFalse(shortcuts.contains("systemImageName:"))
    }

    // MARK: - iOS 16 fallbacks keep the iOS 17 semantics

    /// Text of the first `{ … }` block that starts at or after `marker` (braces counted on stripped code).
    private func block(after marker: String, in code: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: marker),
              let open = code[start.upperBound...].firstIndex(of: "{") else {
            XCTFail("marker \(marker) not found", file: file, line: line)
            return ""
        }
        var depth = 0
        var index = open
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" {
                depth -= 1
                if depth == 0 { return String(code[open...index]) }
            }
            index = code.index(after: index)
        }
        XCTFail("unbalanced block after \(marker)", file: file, line: line)
        return ""
    }

    func testOnChangeCompatFallbackRunsInitialOncePerIdentityAndPassesNewValue() throws {
        let code = Self.codeOnly(try source("Mobile/Sources/Views/Compatibility.swift"))
        let modifier = block(after: "struct OnChangeCompatModifier", in: code)
        // Per-identity flag: `@State` lives with the modifier's identity (outside the `.id` of the root content).
        XCTAssertNotNil(modifier.range(of: #"@State\s+private\s+var\s+didRunInitial\s*:\s*Bool\s*=\s*false"#,
                                       options: .regularExpression), "didRunInitial must be @State, initially false")
        // iOS 17 branch: native onChange with the caller's `initial`, forwarding the new value.
        let iOS17 = block(after: "if #available(iOS 17.0, *)", in: modifier)
        XCTAssertNotNil(iOS17.range(of: #"\.onChange\(of:\s*value,\s*initial:\s*initial\)\s*\{\s*\(_:\s*Value,\s*newValue:\s*Value\)\s*in\s*action\(newValue\)"#,
                                    options: .regularExpression), "iOS 17 branch: \(iOS17)")
        // iOS 16 branch: change → action(newValue); onAppear → once, only if `initial`.
        guard let elseRange = modifier.range(of: "} else {") else {
            return XCTFail("no iOS 16 branch in OnChangeCompatModifier")
        }
        let iOS16 = String(modifier[elseRange.lowerBound...])
        XCTAssertNotNil(iOS16.range(of: #"\.onChange\(of:\s*value\)\s*\{\s*\(newValue:\s*Value\)\s*in\s*action\(newValue\)\s*\}"#,
                                    options: .regularExpression), "iOS 16 change path: \(iOS16)")
        let appear = block(after: ".onAppear", in: iOS16)
        let guardRange = try XCTUnwrap(appear.range(of: #"guard\s+initial\s*,\s*!didRunInitial\s+else\s*\{\s*return\s*\}"#,
                                                    options: .regularExpression), "onAppear guard: \(appear)")
        let setRange = try XCTUnwrap(appear.range(of: "didRunInitial = true"), "flag must be set: \(appear)")
        let callRange = try XCTUnwrap(appear.range(of: "action(value)"), "initial call must pass the current value")
        XCTAssertTrue(guardRange.upperBound <= setRange.lowerBound && setRange.upperBound <= callRange.lowerBound,
                      "order must be guard → set flag → action")
        XCTAssertEqual(appear.components(separatedBy: "action(").count - 1, 1, "exactly one initial call")
    }

    func testCompatToolbarPlacementsMapToSamePositions() throws {
        let code = Self.codeOnly(try source("Mobile/Sources/Views/Compatibility.swift"))
        for (name, modern, legacy) in [("compatTopBarLeading", ".topBarLeading", ".navigationBarLeading"),
                                       ("compatTopBarTrailing", ".topBarTrailing", ".navigationBarTrailing")] {
            let body = block(after: "static var \(name)", in: code)
            let gate = block(after: "if #available(iOS 17.0, *)", in: body)
            XCTAssertTrue(gate.contains("return \(modern)"), "\(name) iOS 17: \(gate)")
            let fallback = body.components(separatedBy: "} else {").dropFirst().joined()
            XCTAssertTrue(fallback.contains("return \(legacy)"), "\(name) iOS 16: \(fallback)")
        }
    }

    func testEmptyStateFallbackShowsSameContent() throws {
        let code = Self.codeOnly(try source("Mobile/Sources/Views/Compatibility.swift"))
        let view = block(after: "struct EmptyStateView", in: code)
        XCTAssertTrue(view.contains("EmptyStateFallbackView(title: title, systemImage: systemImage, description: description)"))
        let fallback = block(after: "struct EmptyStateFallbackView", in: code)
        XCTAssertTrue(fallback.contains("Image(systemName: systemImage)"))
        XCTAssertTrue(fallback.contains("Text(title)"))
        XCTAssertTrue(fallback.contains("if let description"))
        XCTAssertTrue(fallback.contains("Text(description)"))
    }

    func testSceneActivationAfterIdWithInitialAndNotOnScene() throws {
        let code = Self.codeOnly(try source("Mobile/Sources/VocabMobileApp.swift"))
        let app = block(after: "struct VocabMobileApp", in: code)
        let windowGroup = block(after: "WindowGroup", in: app)
        let idRange = try XCTUnwrap(windowGroup.range(of: ".id(model.interfaceLanguage)"))
        let modifierRange = try XCTUnwrap(windowGroup.range(of: ".modifier(SceneActivationModifier(model: model))"),
                                          "SceneActivationModifier must be applied inside WindowGroup")
        // After `.id`: a language change rebuilds the content but keeps the modifier's state → no repeated initial.
        XCTAssertLessThan(idRange.upperBound, modifierRange.lowerBound, "SceneActivationModifier must follow .id(_:)")
        XCTAssertEqual(code.components(separatedBy: "SceneActivationModifier(").count - 1, 1, "applied exactly once")
        // No scene-level observation left (iOS 17-only `Scene.onChange`, and it would double-fire with the modifier).
        XCTAssertFalse(app.contains("scenePhase"), "VocabMobileApp must not observe scenePhase itself")

        let modifier = block(after: "struct SceneActivationModifier", in: code)
        XCTAssertTrue(modifier.contains("@Environment(\\.scenePhase)"))
        XCTAssertNotNil(modifier.range(of: #"\.onChangeCompat\(of:\s*scenePhase,\s*initial:\s*true\)"#,
                                       options: .regularExpression))
        XCTAssertNotNil(modifier.range(of: #"guard\s+newPhase\s*==\s*\.active\s+else\s*\{\s*return\s*\}"#,
                                       options: .regularExpression))
        XCTAssertEqual(modifier.components(separatedBy: "becameActive()").count - 1, 1)
        // I8: зміни відправляються, коли застосунок згортається.
        XCTAssertTrue(block(after: "if newPhase == .background", in: modifier).contains("movedToBackground()"))
    }

    func testMicrophonePermissionFallbackResumesOnceAndStatusMappingMatches() throws {
        let code = Self.codeOnly(try source("Mobile/Sources/Voice/SpeechRecognitionService.swift"))

        let request = block(after: "static func requestRecordPermission()", in: code)
        let gate = block(after: "if #available(iOS 17.0, *)", in: request)
        XCTAssertTrue(gate.contains("return await AVAudioApplication.requestRecordPermission()"))
        let fallback = String(request[request.range(of: gate)!.upperBound...])
        XCTAssertTrue(fallback.contains("withCheckedContinuation"))
        XCTAssertTrue(fallback.contains("AVAudioSession.sharedInstance().requestRecordPermission"))
        XCTAssertEqual(fallback.components(separatedBy: "continuation.resume(").count - 1, 1,
                       "the continuation must be resumed exactly once")
        XCTAssertTrue(fallback.contains("continuation.resume(returning: granted)"))

        let status = block(after: "static func microphoneStatus()", in: code)
        let modern = block(after: "if #available(iOS 17.0, *)", in: status)
        XCTAssertTrue(modern.contains("switch AVAudioApplication.shared.recordPermission"))
        let legacy = String(status[status.range(of: modern)!.upperBound...])
        XCTAssertTrue(legacy.contains("switch AVAudioSession.sharedInstance().recordPermission"))
        func mapping(_ text: String) -> [String] {
            let regex = try! NSRegularExpression( // swiftlint:disable:this force_try
                pattern: #"(case\s+\.\w+|@unknown\s+default)\s*:\s*return\s+\.(\w+)"#
            )
            return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).map { match in
                let ns = text as NSString
                let label = ns.substring(with: match.range(at: 1)).replacingOccurrences(of: #"\s+"#, with: " ",
                                                                                         options: .regularExpression)
                return label + " -> " + ns.substring(with: match.range(at: 2))
            }
        }
        let expected = ["case .granted -> authorized", "case .denied -> denied", "case .undetermined -> notDetermined",
                        "@unknown default -> notDetermined"]
        XCTAssertEqual(mapping(modern), expected, "iOS 17 mapping")
        XCTAssertEqual(mapping(legacy), expected, "iOS 16 mapping must equal the iOS 17 one")
    }

    // MARK: - Scanner self-checks

    func testScannerStripsCommentsAndLiteralsAndRecognisesGates() {
        let sample = """
        // ContentUnavailableView in a comment
        let a = "ContentUnavailableView in a string"
        let b = #"raw .topBarTrailing"#
        /* block /* nested */ AVAudioApplication */
        if #available(iOS 17.0, *) {
            ContentUnavailableView("x", systemImage: "y")
        } else {
            ContentUnavailableView("leak", systemImage: "y")
        }
        @available(iOS 17.0, *)
        struct Modern { let p = ToolbarItemPlacement.topBarTrailing }
        if #available(iOS 16.0, *) { ContentUnavailableView("16 gate is not enough", systemImage: "y") }
        """
        let code = Self.codeOnly(sample)
        XCTAssertFalse(code.contains("in a comment"))
        XCTAssertFalse(code.contains("in a string"))
        XCTAssertFalse(code.contains("raw .topBarTrailing"))
        XCTAssertFalse(code.contains("AVAudioApplication"))
        XCTAssertEqual(code.components(separatedBy: "\n").count, sample.components(separatedBy: "\n").count)
        let lines = ungated(Self.iOS17OnlyPatterns, in: "sample", text: sample).map(\.line)
        XCTAssertEqual(lines.sorted(), [8, 12], "only the else branch and the iOS 16 gate leak")
        // The two-argument onChange action form is iOS 17-only.
        XCTAssertEqual(ungated(Self.iOS17OnlyPatterns[7], in: "s",
                               text: ".onChange(of: x) { (_: Int, new: Int) in }").count, 1)
        XCTAssertEqual(ungated(Self.iOS17OnlyPatterns[7], in: "s", text: ".onChange(of: x) { old, new in }").count, 1)
        XCTAssertEqual(ungated(Self.iOS17OnlyPatterns[7], in: "s", text: ".onChange(of: x) { (new: Int) in }").count, 0)
    }
}
