import AppleBridgeControl
import NIOCore
import NIOHTTP1

// Sits between NIO's HTTP/1 decoder and the conversion to HTTP types, because that conversion
// rewrites an absolute-form target into a path and drops the first `Host` header: only here are the
// raw target and every `Host` value still visible. It refuses a request before routing, and closes a
// connection whose next request has not arrived in full within `requestTimeout`.
final class RequestGuard: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias InboundOut = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    struct Refusal: Equatable {
        let status: HTTPResponseStatus
        let code: String
        let message: String
    }

    private let expectedHost: @Sendable () -> String?
    private let requestTimeout: TimeAmount
    private var deadline: Scheduled<Void>?
    private var refused = false

    init(expectedHost: @escaping @Sendable () -> String?, requestTimeout: TimeAmount) {
        self.expectedHost = expectedHost
        self.requestTimeout = requestTimeout
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { startDeadline(context: context) }
    }

    func channelActive(context: ChannelHandlerContext) {
        startDeadline(context: context)
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        deadline?.cancel()
        deadline = nil
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !refused else { return }
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            if let refusal = Self.refusal(for: head, expectedHost: expectedHost()) {
                refuse(refusal, context: context)
                return
            }
        case .body:
            break
        case .end:
            deadline?.cancel()
            deadline = nil
        }
        context.fireChannelRead(data)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if case .end = unwrapOutboundIn(data) {
            startDeadline(context: context)
        }
        context.write(data, promise: promise)
    }

    static func refusal(for head: HTTPRequestHead, expectedHost: String?) -> Refusal? {
        guard head.version == .http1_1 else {
            return Refusal(status: .badRequest, code: "bad_request", message: "The bridge speaks HTTP/1.1 only.")
        }
        guard isAcceptableTarget(head.uri) else {
            return Refusal(status: .badRequest, code: "bad_target", message: "The request target is not allowed.")
        }
        guard head.headers["Origin"].isEmpty else {
            return Refusal(
                status: .forbidden, code: "forbidden_origin", message: "The bridge refuses requests from web pages.")
        }
        let hosts = head.headers["Host"]
        guard let expectedHost, hosts.count == 1, hosts[0] == expectedHost else {
            return Refusal(status: .forbidden, code: "forbidden_origin", message: "The Host header is not allowed.")
        }
        guard head.headers["Transfer-Encoding"].isEmpty else {
            return Refusal(status: .badRequest, code: "bad_request", message: "A chunked body is not allowed.")
        }
        let lengths = head.headers["Content-Length"]
        guard lengths.count <= 1 else {
            return Refusal(status: .badRequest, code: "bad_request", message: "Send one Content-Length header.")
        }
        if let text = lengths.first {
            guard let length = Int(text), length >= 0 else {
                return Refusal(status: .badRequest, code: "bad_request", message: "The Content-Length is not valid.")
            }
            guard length <= BridgeProtocol.maximumRequestBody else {
                return Refusal(status: .payloadTooLarge, code: "too_large", message: "The request body is too large.")
            }
            if length > 0, head.method == .GET || head.method == .HEAD {
                return Refusal(status: .badRequest, code: "bad_request", message: "A GET request has no body.")
            }
        }
        return nil
    }

    static func isAcceptableTarget(_ target: String) -> Bool {
        guard target.hasPrefix("/") else { return false }
        for forbidden in ["%", "..", "//", "#", "\\"] where target.contains(forbidden) {
            return false
        }
        return true
    }

    private func refuse(_ refusal: Refusal, context: ChannelHandlerContext) {
        refused = true
        deadline?.cancel()
        deadline = nil
        Log.server.notice("Refused a request before routing: \(refusal.code, privacy: .public)")
        let body = Answer.errorBody(code: refusal.code, message: refusal.message)
        var buffer = context.channel.allocator.buffer(capacity: body.count)
        buffer.writeBytes(body)
        let headers = HTTPHeaders([
            ("Content-Type", "application/json"),
            ("Content-Length", String(body.count)),
            ("Cache-Control", "no-store"),
            ("Connection", "close"),
        ])
        context.write(
            wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: refusal.status, headers: headers))),
            promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            bound.value.close(promise: nil)
        }
    }

    private func startDeadline(context: ChannelHandlerContext) {
        deadline?.cancel()
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        deadline = context.eventLoop.scheduleTask(in: requestTimeout) {
            bound.value.close(promise: nil)
        }
    }
}
