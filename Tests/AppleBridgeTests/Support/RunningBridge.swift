import Darwin
import Foundation
import Synchronization

@testable import AppleBridge

// A bridge serving on a free port of 127.0.0.1 for one test.
final class RunningBridge: Sendable {
    let server: BridgeServer
    let port: Int
    private let task: Task<Void, any Error>

    private init(server: BridgeServer, port: Int, task: Task<Void, any Error>) {
        self.server = server
        self.port = port
        self.task = task
    }

    static func start(_ configuration: BridgeConfiguration) async throws -> RunningBridge {
        let (states, continuation) = AsyncStream.makeStream(of: BridgeServer.State.self)
        let server = BridgeServer(configuration: configuration) { continuation.yield($0) }
        let task = Task { try await server.run() }
        for await state in states {
            switch state {
            case .running(let port):
                return RunningBridge(server: server, port: port, task: task)
            case .portInUse, .failed, .stopped:
                throw FixtureError("the bridge did not start: \(state)")
            case .starting:
                continue
            }
        }
        throw FixtureError("the bridge did not start")
    }

    func stop() async {
        task.cancel()
        _ = await task.result
    }
}

// Holds a free port of 127.0.0.1 with a plain listening socket until it is closed.
final class PortHolder: Sendable {
    let port: Int
    private let descriptor = Mutex<Int32>(-1)

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw FixtureError("socket failed") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else {
            Darwin.close(descriptor)
            throw FixtureError("bind failed: \(errno)")
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        self.descriptor.withLock { $0 = descriptor }
    }

    deinit {
        close()
    }

    func close() {
        descriptor.withLock {
            if $0 >= 0 { Darwin.close($0) }
            $0 = -1
        }
    }
}

// Speaks raw HTTP/1.1 over a socket, so a test can send what no HTTP client would. Used by one task
// at a time.
final class RawConnection: @unchecked Sendable {
    private var descriptor: Int32

    init(port: Int, receiveTimeout: Duration = .seconds(5)) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw FixtureError("socket failed") }
        var timeout = timeval(
            tv_sec: Int(receiveTimeout.components.seconds),
            tv_usec: Int32(
                receiveTimeout.components.attoseconds / 1_000_000_000_000))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(descriptor)
            throw FixtureError("connect failed: \(errno)")
        }
    }

    deinit {
        close()
    }

    func close() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
    }

    func send(_ text: String) throws {
        try send(Array(text.utf8))
    }

    func send(_ bytes: [UInt8]) throws {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
            guard written > 0 else { throw FixtureError("send failed: \(errno)") }
            offset += written
        }
    }

    // One response, read until its body is complete or the server closes the connection; `nil` when
    // nothing arrived before the receive timeout or the close.
    func receive() async -> RawResponse? {
        await Self.blocking { self.receiveNow() }
    }

    // Whether the server closed the connection, waiting up to the receive timeout.
    func isClosed() async -> Bool {
        await Self.blocking {
            var byte: UInt8 = 0
            return recv(self.descriptor, &byte, 1, 0) == 0
        }
    }

    // A blocking read on the cooperative pool holds a thread the server needs to answer; with few
    // cores, as on CI, the read then waits out its timeout and shutdown drops unserved connections.
    private static func blocking<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: work()) }
        }
    }

    private func receiveNow() -> RawResponse? {
        var received: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            if let response = RawResponse(received) { return response }
            let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count <= 0 { return RawResponse(received, closed: true) }
            received += buffer[..<count]
        }
    }
}

struct RawResponse: Sendable {
    let status: Int
    let headers: [(String, String)]
    let body: Data

    init?(_ bytes: [UInt8], closed: Bool = false) {
        let separator: [UInt8] = Array("\r\n\r\n".utf8)
        guard let end = bytes.firstRange(of: separator) else { return nil }
        let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let statusParts = head.first?.split(separator: " ") ?? []
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else { return nil }
        var headers: [(String, String)] = []
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers.append(
                (
                    String(line[..<colon]).lowercased(),
                    line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                ))
        }
        let body = bytes[end.upperBound...]
        let length = headers.first { $0.0 == "content-length" }.flatMap { Int($0.1) }
        if let length {
            guard body.count >= length else { return nil }
            self.body = Data(body.prefix(length))
        } else {
            guard closed else { return nil }
            self.body = Data(body)
        }
        self.status = status
        self.headers = headers
    }

    func header(_ name: String) -> String? {
        headers.first { $0.0 == name.lowercased() }?.1
    }

    var error: String? {
        (try? JSONDecoder().decode(ErrorReply.self, from: body))?.error
    }
}
