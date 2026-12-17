// FakeHTTPListener.swift: minimal HTTP/1.1 server on 127.0.0.1 for the fakes and for tests.
//
// Purpose: one request per connection (Connection: close), recorded and answered by a caller-supplied responder. The
//   base of `FakeRenderer` and of the test-side `FakeHTTPServer`.
// Context: development only; Apple-only (Network.framework). Binds 127.0.0.1 only. A request larger than
//   `maxRequestBytes` is answered 413 without reaching the responder or the record; the rest of that upload is
//   drained (bounded) so the client sees the 413 instead of a reset. The responder runs on the listener's serial queue.
// Dependencies: Foundation, Network.
import Foundation
import Network

public final class FakeHTTPListener: @unchecked Sendable {
    public struct Request: Equatable, Sendable {
        public let method: String
        public let path: String
        public let headers: [String: String]
        public let body: Data
    }

    public struct Response: Sendable {
        public var status: Int
        public var headers: [String: String]
        public var body: Data
        public var contentType: String

        public init(status: Int, contentType: String = "text/xml; charset=\"utf-8\"", headers: [String: String] = [:],
                    body: Data = Data()) {
            self.status = status
            self.contentType = contentType
            self.headers = headers
            self.body = body
        }
    }

    public static let maxRequestBytes = 1 << 20
    private static let drainLimit = 8 << 20

    private let queue = DispatchQueue(label: "FakeHTTPListener")
    private let lock = NSLock()
    private var listener: NWListener!
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var requests: [Request] = []
    private var responder: @Sendable (Request) -> Response
    public private(set) var port: UInt16 = 0

    private init(respond: @escaping @Sendable (Request) -> Response) { responder = respond }

    public var baseURL: String { "http://127.0.0.1:\(port)" }

    public var received: [Request] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    public func setResponder(_ respond: @escaping @Sendable (Request) -> Response) {
        lock.lock(); defer { lock.unlock() }
        responder = respond
    }

    /// Starts listening on 127.0.0.1; `port` 0 picks an ephemeral port.
    public static func start(port requestedPort: UInt16 = 0,
                             respond: @escaping @Sendable (Request) -> Response) async throws -> FakeHTTPListener {
        let server = FakeHTTPListener(respond: respond)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        server.listener = try NWListener(using: params)
        server.listener.newConnectionHandler = { conn in server.accept(conn) }
        server.port = try await withCheckedThrowingContinuation { c in
            let once = NSLock()
            nonisolated(unsafe) var done = false
            server.listener.stateUpdateHandler = { state in
                once.lock(); defer { once.unlock() }
                guard !done else { return }
                switch state {
                case .ready: done = true; c.resume(returning: server.listener.port?.rawValue ?? 0)
                case .failed(let e): done = true; c.resume(throwing: e)
                default: break
                }
            }
            server.listener.start(queue: server.queue)
        }
        return server
    }

    public func stop() {
        listener.cancel()
        lock.lock()
        let open = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        for conn in open { conn.cancel() }
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        lock.lock()
        connections[id] = conn
        lock.unlock()
        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.forget(id) }
            if case .failed = state { self?.forget(id) }
        }
        conn.start(queue: queue)
        read(conn, buffer: Data())
    }

    private func forget(_ id: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        connections.removeValue(forKey: id)
    }

    private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch Self.parse(buffer) {
            case .complete(let request):
                lock.lock()
                requests.append(request)
                let respond = responder
                lock.unlock()
                reply(conn, respond(request), then: .close)
            case .tooLarge:
                reply(conn, Response(status: 413), then: .drain(Self.drainLimit))
            case .malformed:
                reply(conn, Response(status: 400), then: .close)
            case .incomplete:
                if error != nil || isComplete { conn.cancel() } else { read(conn, buffer: buffer) }
            }
        }
    }

    private enum After { case close, drain(Int) }

    private func reply(_ conn: NWConnection, _ response: Response, then after: After) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        head += "Content-Type: \(response.contentType)\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
        for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        conn.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { [weak self] _ in
            switch after {
            case .close: conn.cancel()
            case .drain(let remaining): self?.drain(conn, remaining: remaining)
            }
        })
    }

    private func drain(_ conn: NWConnection, remaining: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            let left = remaining - (data?.count ?? 0)
            if error != nil || isComplete || left <= 0 { conn.cancel() } else { self?.drain(conn, remaining: left) }
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 307: "Temporary Redirect"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 413: "Payload Too Large"
        case 500: "Internal Server Error"
        default: "Status"
        }
    }

    private enum Parsed { case incomplete, complete(Request), tooLarge, malformed }

    /// Works on bytes: Swift strings treat "\r\n" as one Character, so character offsets would misplace the body.
    private static func parse(_ buffer: Data) -> Parsed {
        if buffer.count > maxRequestBytes { return .tooLarge }
        let bytes = [UInt8](buffer)
        let separator: [UInt8] = [13, 10, 13, 10]
        guard bytes.count >= 4,
              let headEnd = (0...(bytes.count - 4)).first(where: { Array(bytes[$0..<$0 + 4]) == separator })
        else { return .incomplete }
        let head = String(decoding: bytes[..<headEnd], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .malformed }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return .malformed }
        if length > maxRequestBytes { return .tooLarge }
        let body = bytes[(headEnd + 4)...]
        guard body.count >= length else { return .incomplete }
        return .complete(Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers,
                                 body: Data(body.prefix(length))))
    }
}
