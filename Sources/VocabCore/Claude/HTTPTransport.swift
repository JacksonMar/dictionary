import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Мінімальний HTTP-транспорт (для ін'єкції в тестах).
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Транспорт через `URLSession.dataTask` + continuation: однаково працює на macOS і Linux
/// (не покладаємось на `data(for:)` у FoundationNetworking). Тести — `MockURLProtocol` у конфігурації сесії.
public struct URLSessionTransport: HTTPTransport, @unchecked Sendable {
    // `URLSession` потокобезпечний; `@unchecked` — бо на деяких SDK він не позначений `Sendable`.
    private let session: URLSession

    public init(session: URLSession) {
        self.session = session
    }

    /// Транспорт застосунків: без кешу й cookies на диску та без переходів за HTTP-переадресацією.
    public static func secure() -> URLSessionTransport {
        URLSessionTransport(session: URLSession(
            configuration: .ephemeral, delegate: RedirectBlocker(), delegateQueue: nil
        ))
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let httpResponse = response as? HTTPURLResponse else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                    return
                }
                continuation.resume(returning: (data ?? Data(), httpResponse))
            }
            task.resume()
        }
    }
}

/// Anthropic і Dropbox не використовують переадресацію, а `URLSession` передав би на нову адресу заголовок
/// `x-api-key` і тіло з токеном. Тому відповідь 3xx повертається як є.
final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
