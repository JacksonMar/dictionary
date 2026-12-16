import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VocabCore

/// Публічні обіцянки README/AGENTS.md: приклад файлу імпорту чинний, ключі не йдуть за переадресацією.
final class PublicSafetyTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func testImportExampleInAgentsGuideIsValid() throws {
        let guide = try String(contentsOf: Self.root.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        let start = try XCTUnwrap(guide.range(of: "```json\n"))
        let end = try XCTUnwrap(guide.range(of: "\n```", range: start.upperBound..<guide.endIndex))
        let parsed = try DictionaryImporter.parse(Data(guide[start.upperBound..<end.lowerBound].utf8))
        XCTAssertEqual(parsed.skippedReasons, [])
        XCTAssertEqual(parsed.entries.map(\.word), ["flaky", "rollback"])
        XCTAssertEqual(parsed.entries.map(\.status), [.ready, .pending])
    }

    func testRedirectIsNotFollowed() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        let session = URLSession(configuration: .ephemeral)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil))
        let called = expectation(description: "completion")
        RedirectBlocker().urlSession(
            session, task: session.dataTask(with: url), willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: url)
        ) { request in
            XCTAssertNil(request)
            called.fulfill()
        }
        wait(for: [called], timeout: 1)
    }

    /// Застосунки створюють мережевий транспорт лише через `URLSessionTransport.secure()`.
    func testAppsUseOnlySecureTransport() throws {
        for folder in ["App/Sources", "Mobile/Sources", "Extensions"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: Self.root.appendingPathComponent(folder).path))
            for case let path as String in files where path.hasSuffix(".swift") {
                let code = try String(contentsOf: Self.root.appendingPathComponent(folder + "/" + path), encoding: .utf8)
                XCTAssertFalse(code.contains("URLSession("), "\(folder)/\(path)")
                XCTAssertFalse(code.contains("URLSession.shared"), "\(folder)/\(path)")
            }
        }
    }
}
