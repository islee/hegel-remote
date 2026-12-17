// FakeHTTPServer: minimal HTTP/1.1 server on 127.0.0.1 (ephemeral port) that records requests and answers
// with canned bodies, for driver and custom-button tests. A thin wrapper over HegelFakeAmp's FakeHTTPListener.
import Foundation
import HegelFakeAmp

final class FakeHTTPServer: @unchecked Sendable {
    struct Request: Equatable, Sendable {
        var method: String
        var path: String          // path + query, as sent
        var headers: [String: String]
        var body: String
    }

    private let listener: FakeHTTPListener

    private init(listener: FakeHTTPListener) { self.listener = listener }

    var port: UInt16 { listener.port }
    var baseURL: String { listener.baseURL }
    var received: [Request] { listener.received.map(Self.convert) }

    func respond(_ responder: @escaping @Sendable (Request) -> (status: Int, body: String)) {
        listener.setResponder { request in
            let (status, body) = responder(Self.convert(request))
            return FakeHTTPListener.Response(status: status, contentType: "text/xml", body: Data(body.utf8))
        }
    }

    static func start() async throws -> FakeHTTPServer {
        let listener = try await FakeHTTPListener.start { _ in
            FakeHTTPListener.Response(status: 200, contentType: "text/xml")
        }
        return FakeHTTPServer(listener: listener)
    }

    func stop() { listener.stop() }

    private static func convert(_ r: FakeHTTPListener.Request) -> Request {
        Request(method: r.method, path: r.path, headers: r.headers, body: String(decoding: r.body, as: UTF8.self))
    }
}
