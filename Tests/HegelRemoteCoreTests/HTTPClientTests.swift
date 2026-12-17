import Foundation
import HegelFakeAmp
import HegelStreamer
import Testing
@testable import HegelRemoteCore

@Suite struct HTTPClientTests {
    @Test func redirectIsNotFollowed() async throws {
        let listener = try await FakeHTTPListener.start { request in
            if request.path == "/moved" {
                return FakeHTTPListener.Response(status: 307, headers: ["Location": "/ok"])
            }
            return FakeHTTPListener.Response(status: 200)
        }
        defer { listener.stop() }
        let client = URLSessionHTTPClient(timeout: 3)
        let url = try #require(URL(string: listener.baseURL + "/moved"))
        let (_, response) = try await client.perform(URLRequest(url: url))
        #expect(response.statusCode == 307)
        #expect(listener.received.count == 1)
        await #expect(throws: PlaybackError.httpStatus(307)) {
            try await client.perform(HTTPRequestSpec(method: "POST", url: listener.baseURL + "/moved"))
        }
    }

    @Test func oversizedBodyIsRejected() async throws {
        let listener = try await FakeHTTPListener.start { request in
            let size = request.path == "/big" ? maxBodyBytes + 1 : maxBodyBytes
            return FakeHTTPListener.Response(status: 200, body: Data(repeating: 0x61, count: size))
        }
        defer { listener.stop() }
        let client = URLSessionHTTPClient(timeout: 5)
        let big = try #require(URL(string: listener.baseURL + "/big"))
        let small = try #require(URL(string: listener.baseURL + "/small"))
        await #expect(throws: StreamerError.bodyTooLarge) { try await client.perform(URLRequest(url: big)) }
        let (data, _) = try await client.perform(URLRequest(url: small))
        #expect(data.count == maxBodyBytes)
    }
}
