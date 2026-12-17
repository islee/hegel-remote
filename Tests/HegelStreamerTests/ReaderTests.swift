import Foundation
import Testing
@testable import HegelStreamer

actor StubHTTP: StreamerHTTP {
    private(set) var requests: [URLRequest] = []
    private var responses: [String: (Int, Data)]

    init(_ responses: [String: (Int, Data)]) { self.responses = responses }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = request.url!
        let (status, body) = responses[url.absoluteString] ?? (404, Data())
        return (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

final class TraceLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(String, Data)] = []
    func add(_ name: String, _ data: Data) { lock.lock(); items.append((name, data)); lock.unlock() }
    var all: [(String, Data)] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite struct ReaderTests {
    static let descURL = URL(string: "http://192.0.2.10:38400/description.xml")!
    static let avtControl = "http://192.0.2.10:38400/ctl/avt"
    static let renderingControl = "http://192.0.2.10:38400/ctl/rc"

    static func description(rendering: Bool = true) -> Data {
        let rc = rendering ? "<service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>"
            + "<serviceId>x</serviceId><controlURL>/ctl/rc</controlURL></service>" : ""
        return Data("""
        <root><device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName>R</friendlyName>\
        <serviceList><service><serviceType>\(Fixture.avt)</serviceType><serviceId>y</serviceId><controlURL>/ctl/avt</controlURL></service>\(rc)\
        </serviceList></device></root>
        """.utf8)
    }

    static func stub(extra: [String: (Int, Data)] = [:], rendering: Bool = true) -> StubHTTP {
        StubHTTP([descURL.absoluteString: (200, description(rendering: rendering))].merging(extra) { _, new in new })
    }

    @Test func postsToDescribedControlURL() async throws {
        let http = Self.stub(extra: [Self.avtControl: (200, Fixture.soapResponse("GetTransportInfo", [("CurrentTransportState", "PLAYING")]))])
        let info = try await RendererReader(descriptionURL: Self.descURL, http: http).transportInfo()
        #expect(info.state == .playing)
        let post = try #require(await http.requests.last)
        #expect(post.url?.absoluteString == Self.avtControl)
        #expect(post.httpMethod == "POST")
        #expect(post.value(forHTTPHeaderField: "SOAPACTION") == "\"urn:schemas-upnp-org:service:AVTransport:1#GetTransportInfo\"")
        #expect(String(decoding: post.httpBody ?? Data(), as: UTF8.self).contains("<InstanceID>0</InstanceID>"))
    }

    @Test func descriptionFetchedOnce() async throws {
        let http = Self.stub(extra: [Self.avtControl: (200, Fixture.soapResponse("GetTransportInfo", [("CurrentTransportState", "STOPPED")]))])
        let reader = RendererReader(descriptionURL: Self.descURL, http: http)
        _ = try await reader.transportInfo()
        _ = try await reader.transportInfo()
        let gets = await http.requests.filter { $0.httpMethod == "GET" }
        #expect(gets.count == 1)
    }

    @Test func faultAndHTTPStatus() async throws {
        let fault = Self.stub(extra: [Self.avtControl: (500, Fixture.faultBody)])
        let expected = try #require(SOAP.parseFault(Fixture.faultBody))
        await #expect(throws: StreamerError.soapFault(expected)) {
            try await RendererReader(descriptionURL: Self.descURL, http: fault).transportInfo()
        }
        await #expect(throws: StreamerError.httpStatus(404)) {
            try await RendererReader(descriptionURL: Self.descURL, http: Self.stub()).transportInfo()
        }
    }

    @Test func http500WithoutFaultIsHTTPStatus() async {
        let http = Self.stub(extra: [Self.avtControl: (500, Data("<html>boom</html>".utf8))])
        await #expect(throws: StreamerError.httpStatus(500)) { try await RendererReader(descriptionURL: Self.descURL, http: http).transportInfo() }
    }

    @Test func http200WithFaultIsFault() async throws {
        let http = Self.stub(extra: [Self.avtControl: (200, Fixture.faultBody)])
        let expected = try #require(SOAP.parseFault(Fixture.faultBody))
        await #expect(throws: StreamerError.soapFault(expected)) { try await RendererReader(descriptionURL: Self.descURL, http: http).transportInfo() }
    }

    @Test func oversizedBodiesAreRejected() async throws {
        let big = Data(repeating: 0x20, count: maxBodyBytes + 1)
        let soap = Self.stub(extra: [Self.avtControl: (200, big)])
        await #expect(throws: StreamerError.bodyTooLarge) { try await RendererReader(descriptionURL: Self.descURL, http: soap).transportInfo() }
        let desc = StubHTTP([Self.descURL.absoluteString: (200, big)])
        await #expect(throws: StreamerError.bodyTooLarge) { try await RendererReader(descriptionURL: Self.descURL, http: desc).description() }
        let url = URL(string: "http://192.0.2.10:7000/info")!
        await #expect(throws: StreamerError.bodyTooLarge) { try await AirPlayInfo.fetch(url, http: StubHTTP([url.absoluteString: (200, big)])) }
        let atCap = Self.stub(extra: [Self.avtControl: (200, Fixture.soapResponse("GetTransportInfo", [("CurrentTransportState", "PLAYING")]))])
        #expect(try await RendererReader(descriptionURL: Self.descURL, http: atCap).transportInfo().state == .playing)
    }

    @Test func volumeAndActions() async throws {
        let http = Self.stub(extra: [
            Self.renderingControl: (200, Fixture.soapResponse("GetVolume", [("CurrentVolume", "37")])),
            Self.avtControl: (200, Fixture.soapResponse("GetCurrentTransportActions", [("Actions", "Play,Stop, Pause")])),
        ])
        let reader = RendererReader(descriptionURL: Self.descURL, http: http)
        #expect(try await reader.volume() == 37)
        let post = try #require(await http.requests.last)
        #expect(post.url?.absoluteString == Self.renderingControl)
        #expect(String(decoding: post.httpBody ?? Data(), as: UTF8.self).contains("<Channel>Master</Channel>"))
        #expect(try await reader.currentTransportActions() == ["Play", "Stop", "Pause"])
    }

    @Test func missingRenderingControl() async {
        let reader = RendererReader(descriptionURL: Self.descURL, http: Self.stub(rendering: false))
        do { _ = try await reader.volume(); Issue.record("no throw") } catch {
            #expect(error as? StreamerError == .missingService("RenderingControl"))
        }
    }

    @Test func airPlayFetch() async throws {
        let url = URL(string: "http://192.0.2.10:7000/info")!
        let plist = try PropertyListSerialization.data(fromPropertyList: ["statusFlags": 2052], format: .binary, options: 0)
        let ok = StubHTTP([url.absoluteString: (200, plist)])
        #expect(try await AirPlayInfo.fetch(url, http: ok).sessionHint)
        do { _ = try await AirPlayInfo.fetch(url, http: StubHTTP([:])); Issue.record("no throw") } catch {
            #expect(error as? StreamerError == .httpStatus(404))
        }
    }

    @Test func traceSeesDescriptionThenBodies() async throws {
        let log = TraceLog()
        let http = Self.stub(extra: [Self.avtControl: (500, Fixture.faultBody)])
        let reader = RendererReader(descriptionURL: Self.descURL, http: http, trace: { log.add($0, $1) })
        _ = try? await reader.transportInfo()
        let names = log.all.map(\.0)
        #expect(names == ["description", "GetTransportInfo"])
        #expect(log.all.last?.1 == Fixture.faultBody)
    }
}
