import Foundation

/// Signed requests to a bridge on 127.0.0.1, with every answer's signature checked.
public struct BridgeClient: Sendable {
    public enum Failure: Error, Equatable {
        /// Nothing answered on the port, or the answer did not arrive in time.
        case unreachable(String)
        /// An answer came without a valid signature: another program, or a bridge with another key.
        case notTheBridge
        /// An unsigned refusal: the plugin is not approved, or another program answered.
        case refused(status: Int, error: String)
    }

    /// An answer whose signature proved it came from the bridge.
    public struct Reply: Sendable, Equatable {
        public let status: Int
        public let body: Data
    }

    public let port: Int
    let timeout: TimeInterval

    public init(port: Int, timeout: Duration = .seconds(15)) {
        self.port = port
        self.timeout = TimeInterval(timeout.components.seconds)
    }

    /// The protocol version the bridge speaks, from the unsigned `GET /v1/hello`.
    public func hello() async throws(Failure) -> Int {
        let (status, _, body) = try await send(target: "/v1/hello", authorization: nil)
        guard status == 200, let hello = try? JSONDecoder().decode(Hello.self, from: body),
            hello.bridge == "apple-bridge"
        else { throw .notTheBridge }
        return hello.protocol
    }

    public func get(_ target: String, plugin: BridgePlugin, key: BridgeKey, now: Date = Date()) async throws(Failure)
        -> Reply
    {
        let timestamp = Int64(now.timeIntervalSince1970.rounded(.down))
        let nonce = BridgeSignature.makeNonce()
        let canonical = BridgeSignature.canonicalRequest(
            method: "GET", target: target, timestamp: timestamp, nonce: nonce, body: Data())
        let authorization = BridgeSignature.authorization(
            plugin: plugin.rawValue, timestamp: timestamp, nonce: nonce,
            signature: BridgeSignature.sign(canonical, key: key))
        let (status, signature, body) = try await send(target: target, authorization: authorization)
        if BridgeSignature.isValidResponse(header: signature, nonce: nonce, status: status, body: body, key: key) {
            return Reply(status: status, body: body)
        }
        if status == 401 || status == 403, let refusal = try? JSONDecoder().decode(Refusal.self, from: body) {
            throw .refused(status: status, error: refusal.error)
        }
        throw .notTheBridge
    }

    private func send(target: String, authorization: String?) async throws(Failure) -> (Int, String?, Data) {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(target)") else { throw .unreachable("bad target") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        if let authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RefuseRedirects())
        } catch {
            throw .unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw .notTheBridge }
        return (http.statusCode, http.value(forHTTPHeaderField: BridgeProtocol.responseSignatureHeader), data)
    }

    private struct Refusal: Decodable {
        let error: String
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
