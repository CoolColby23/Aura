import Foundation

/// Answers each request with a closure, so tests can run side by side.
final class ScriptedWeb: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, String) async throws -> (Int, [String: String], Data)
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    private static let lock = NSLock()

    static func session(_ handler: @escaping Handler) -> URLSession {
        let id = UUID().uuidString
        lock.withLock { handlers[id] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedWeb.self]
        configuration.httpAdditionalHeaders = ["X-Test": id]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            stream.close()
        }
        let handler = Self.lock.withLock { Self.handlers[request.value(forHTTPHeaderField: "X-Test") ?? ""] }
        let text = String(decoding: body, as: UTF8.self)
        Task {
            do {
                guard let handler else { throw URLError(.badServerResponse) }
                let (status, headers, data) = try await handler(request, text)
                client?.urlProtocol(
                    self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!,
                    cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    override func stopLoading() {}
}
