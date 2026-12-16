import Foundation
import XCTest
import VocabCore

/// Dropbox і Claude за одним транспортом: файл у пам'яті та порядок запитів. Спільний з тестами iOS за шляхом у
/// `project.yml`.
final class FakeCloud: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (data: Data, revision: Int)] = [:]
    private var revision = 0
    private var recorded: [String] = []
    private var failures: [String: Int] = [:]
    var grantedScope: String?
    /// download відповідає 401 `missing_scope`.
    var missingScope = false

    var calls: [String] { locked { recorded } }
    func count(_ name: String) -> Int { calls.filter { $0 == name }.count }
    func fail(_ name: String, status: Int) { locked { failures[name] = status } }
    func file(_ path: String = "/dictionary.json") -> Data? { locked { files[path]?.data } }
    func setFile(_ entries: [Entry], path: String = "/dictionary.json") throws {
        let data = try JSONCoding.makeEncoder().encode(DictionaryFile(entries: entries))
        locked { revision += 1; files[path] = (data, revision) }
    }
    func words(_ path: String = "/dictionary.json") throws -> [String] {
        guard let data = file(path) else { return [] }
        return try JSONCoding.makeDecoder().decode(DictionaryFile.self, from: data).entries.map(\.word).sorted()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let name = url.lastPathComponent
        locked { recorded.append(name) }
        let (status, headers, body) = try locked { try reply(name, request) }
        let response = try XCTUnwrap(
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        )
        return (body, response)
    }

    private func reply(_ name: String, _ request: URLRequest) throws -> (Int, [String: String], Data) {
        func json(_ status: Int, _ object: [String: Any]) throws -> (Int, [String: String], Data) {
            (status, [:], try JSONSerialization.data(withJSONObject: object))
        }
        if let status = failures.removeValue(forKey: name) { return try json(status, [:]) }
        let argument = try request.value(forHTTPHeaderField: "Dropbox-API-Arg").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        } ?? nil
        let path = argument?["path"] as? String ?? ""
        switch name {
        case "token":
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            guard body.contains("GOOD-CODE") || body.contains("REFRESH") else {
                return try json(400, ["error": "invalid_grant"])
            }
            var reply: [String: Any] = ["access_token": "ACCESS", "expires_in": 14400, "refresh_token": "REFRESH"]
            if let grantedScope { reply["scope"] = grantedScope }
            return try json(200, reply)
        case "get_current_account":
            return try json(200, ["account_id": "dbid:1", "name": ["display_name": "Test User"]])
        case "download" where missingScope:
            return try json(401, [
                "error_summary": "missing_scope/", "error": [".tag": "missing_scope", "required_scope": "files.content.read"],
            ])
        case "download":
            guard let file = files[path] else { return try json(409, ["error_summary": "path/not_found/"]) }
            return (200, ["Dropbox-API-Result": "{\"rev\": \"\(file.revision)\"}"], file.data)
        case "upload":
            revision += 1
            files[path] = (request.httpBody ?? Data(), revision)
            return try json(200, [:])
        case "revoke":
            return (200, [:], Data("null".utf8))
        default:
            // Claude: відповідь не важлива, лише факт і порядок запиту.
            return try json(400, [:])
        }
    }
}
