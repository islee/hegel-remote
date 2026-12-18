import Foundation
import HegelFakeAmp
import Testing
@testable import HegelRemoteCore
@testable import HegelStreamer

/// EgressPolicy and the two read senders, the amp-host refusal of custom buttons, and host normalisation.
@Suite @MainActor struct EgressPolicyTests {
    static let avt = "urn:schemas-upnp-org:service:AVTransport:1"
    static let read = "<InstanceID>0</InstanceID>"
    static let playArgs = "<InstanceID>0</InstanceID><Speed>1</Speed>"
    static let ampRefusal = "Custom buttons cannot send HTTP to the amplifier's address."

    struct Passed: Error {}

    struct CheckOnly: StreamerHTTP {
        func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try EgressPolicy.check(request)
            throw Passed()
        }
    }

    static func envelope(_ action: String, _ inner: String, service: String = avt) -> String {
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
            + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
            + "<s:Body><u:\(action) xmlns:u=\"\(service)\">\(inner)</u:\(action)></s:Body></s:Envelope>"
    }

    static func request(header: String?, body: Data?, method: String = "POST") -> URLRequest {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:9/ctl")!)
        r.httpMethod = method
        r.httpBody = body
        if let header { r.setValue("\"\(avt)#\(header)\"", forHTTPHeaderField: "SOAPACTION") }
        return r
    }

    static func refusal(header: String, body: Data?, method: String = "POST") -> EgressRefusal? {
        do { try EgressPolicy.check(request(header: header, body: body, method: method)); return nil } catch { return error as? EgressRefusal }
    }

    static func refusal(_ request: URLRequest) -> EgressRefusal? {
        do { try EgressPolicy.check(request); return nil } catch { return error as? EgressRefusal }
    }

    static func canonicalBody(_ action: String = "GetTransportInfo") throws -> Data {
        try SOAP.envelope(serviceType: avt, action: action, arguments: [("InstanceID", "0")])
    }

    func waitUntil(_ timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    func makeController(ampHost: String, http: any HTTPClient) -> (AmpController, UserDefaults, String) {
        let name = "EgressPolicyTests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        let settings = SettingsStore(defaults: defaults)
        settings.ampAddress = AmpAddress(host: ampHost, port: 50001)
        return (AmpController(settings: settings, http: http), defaults, name)
    }

    @Test func canonicalReadPasses() throws {
        #expect(Data(Self.envelope("GetTransportInfo", Self.read).utf8) == (try Self.canonicalBody()))
        try EgressPolicy.check(Self.request(header: "GetTransportInfo", body: try Self.canonicalBody()))
    }

    @Test func everyReadActionPasses() async throws {
        let argumentLists: [[(String, String)]] = [
            [], [("InstanceID", "0"), ("Channel", "Master")], [("ObjectID", "a&b<c>\"d'é 日本"), ("Filter", "*")],
        ]
        for action in ReadAction.allCases {
            for arguments in argumentLists {
                let service = ServiceEndpoint(serviceType: "urn:schemas-upnp-org:service:\(action.serviceKind):1", serviceId: "x",
                                              controlURL: URL(string: "http://127.0.0.1:9/ctl")!, eventSubURL: nil)
                await #expect(throws: Passed.self) {
                    _ = try await SOAPClient(http: CheckOnly(), trace: nil).call(action, on: service, arguments: arguments)
                }
            }
        }
    }

    @Test func rendererReadsPassThroughBothSenders() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        var options = FakeRenderer.Options()
        options.declaredWrites = []
        let renderer = try await FakeRenderer.start(amp: amp, options: options)
        defer { renderer.stop() }
        let senders: [any StreamerHTTP] = [URLSessionHTTPClient(timeout: 3), URLSessionStreamerHTTP(timeout: 3)]
        for http in senders {
            let reader = RendererReader(descriptionURL: renderer.descriptionURL, http: http)
            _ = try await reader.description()
            _ = try await reader.transportInfo()
            _ = try await reader.mediaInfo()
            _ = try await reader.positionInfo()
            _ = try await reader.volume()
            _ = try await reader.mute()
            _ = try await reader.protocolInfoSink()
            _ = try await reader.currentTransportActions()
        }
        #expect(renderer.undeclared.isEmpty)
    }

    @Test func readHeaderOverWriteBodyRefused() {
        #expect(Self.refusal(header: "GetMediaInfo", body: Data(Self.envelope("Play", Self.playArgs).utf8)) == .bodyNotCanonical)
    }

    @Test func readHeaderOverOtherReadBodyRefused() {
        #expect(Self.refusal(header: "GetMediaInfo", body: Data(Self.envelope("GetTransportInfo", Self.read).utf8)) == .bodyNotCanonical)
    }

    @Test func writeActionHeaderRefused() {
        #expect(Self.refusal(header: "Play", body: Data(Self.envelope("Play", Self.playArgs).utf8)) == .notARead)
    }

    @Test func commentVariantRefused() {
        let body = Data(Self.envelope("GetTransportInfo", "<!-- x -->" + Self.read).utf8)
        #expect(Self.refusal(header: "GetTransportInfo", body: body) == .bodyNotCanonical)
    }

    @Test func cdataVariantRefused() {
        let body = Data(Self.envelope("GetTransportInfo", "<InstanceID><![CDATA[0]]></InstanceID>").utf8)
        #expect(Self.refusal(header: "GetTransportInfo", body: body) == .bodyNotCanonical)
    }

    @Test func secondBodyChildRefused() throws {
        let text = String(decoding: try Self.canonicalBody(), as: UTF8.self)
            .replacingOccurrences(of: "</s:Body>", with: "<u:Play xmlns:u=\"\(Self.avt)\">\(Self.playArgs)</u:Play></s:Body>")
        #expect(Self.refusal(header: "GetTransportInfo", body: Data(text.utf8)) == .bodyNotCanonical)
    }

    @Test func attributeVariantRefused() throws {
        let text = String(decoding: try Self.canonicalBody(), as: UTF8.self)
            .replacingOccurrences(of: "xmlns:u=\"\(Self.avt)\">", with: "xmlns:u=\"\(Self.avt)\" x=\"&lt;u:Play/&gt;\">")
        #expect(Self.refusal(header: "GetTransportInfo", body: Data(text.utf8)) == .bodyNotCanonical)
    }

    @Test func utf16VariantRefused() throws {
        let body = try #require(Self.envelope("GetTransportInfo", Self.read).data(using: .utf16))
        #expect(Self.refusal(header: "GetTransportInfo", body: body) == .bodyNotCanonical)
    }

    @Test func soapActionFormRefused() throws {
        let body = try Self.canonicalBody()
        #expect(Self.refusal(header: "GetTransportInfo", body: body, method: "GET") == .soapActionForm)
        #expect(Self.refusal(header: "GetTransportInfo", body: nil) == .soapActionForm)
        var stream = Self.request(header: "GetTransportInfo", body: nil)
        stream.httpBodyStream = InputStream(data: body)
        #expect(Self.refusal(stream) == .soapActionForm)
        var unquoted = Self.request(header: nil, body: body)
        unquoted.setValue("\(Self.avt)#GetTransportInfo", forHTTPHeaderField: "SOAPACTION")
        #expect(Self.refusal(unquoted) == .soapActionForm)
        var second = Self.request(header: "GetTransportInfo", body: body)
        second.setValue("\"\(Self.avt)#Play\"", forHTTPHeaderField: "01-SOAPACTION")
        #expect(Self.refusal(second) == .soapActionForm)
        var badService = Self.request(header: nil, body: body)
        badService.setValue("\"urn:x#GetTransportInfo\"", forHTTPHeaderField: "SOAPACTION")
        #expect(Self.refusal(badService) == .soapActionForm)
    }

    @Test func crlfMethodRefused() throws {
        var r = Self.request(header: nil, body: nil)
        r.httpMethod = "POST /ctl HTTP/1.1\r\nSOAPACTION: \"\(Self.avt)#Play\"\r\nX-A:"
        #expect(Self.refusal(r) == .methodNotToken)
        #expect(throws: EgressRefusal.methodNotToken) { try HTTPRequestSpec(method: "post\r\nX: y", url: "http://127.0.0.1:9/").makeRequest() }
        #expect(throws: EgressRefusal.methodNotToken) { try HTTPRequestSpec(method: "", url: "http://127.0.0.1:9/").makeRequest() }
        #expect(try HTTPRequestSpec(method: "post", url: "http://127.0.0.1:9/").makeRequest().httpMethod == "POST")
    }

    @Test func sendersRefuseBeforeAnyByte() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        var options = FakeRenderer.Options()
        options.declaredWrites = []
        let renderer = try await FakeRenderer.start(amp: amp, options: options)
        defer { renderer.stop() }
        let service = try #require(try await RendererReader(descriptionURL: renderer.descriptionURL).description().service("AVTransport"))
        var request = URLRequest(url: service.controlURL)
        request.httpMethod = "POST"
        request.setValue("\"\(service.serviceType)#GetMediaInfo\"", forHTTPHeaderField: "SOAPACTION")
        request.httpBody = Data(Self.envelope("Play", Self.playArgs, service: service.serviceType).utf8)
        let before = renderer.transportState
        func receivedCount() -> Int { renderer.events.entries.filter { $0.source == .renderer && $0.kind == .received }.count }
        let receivedBefore = receivedCount()
        let senders: [any StreamerHTTP] = [URLSessionHTTPClient(timeout: 3), URLSessionStreamerHTTP(timeout: 3)]
        for http in senders {
            do {
                _ = try await http.perform(request)
                Issue.record("sender sent a refused request")
            } catch {
                #expect((error as? EgressRefusal)?.rule == "soap-body-canonical")
            }
        }
        #expect(receivedCount() == receivedBefore)
        #expect(renderer.transportState == before)
        #expect(renderer.undeclared.isEmpty)
    }

    @Test func smuggledBodyRefused() async throws {
        let server = try await FakeHTTPServer.start()
        defer { server.stop() }
        let text = "POST /ctl HTTP/1.1\r\nHost: x\r\nSOAPACTION: \"\(Self.avt)#SetVolume\"\r\nContent-Length: 0\r\n\r\n"
        var request = URLRequest(url: URL(string: "\(server.baseURL)/hook")!)
        request.httpMethod = "POST"
        request.httpBody = Data(text.utf8)
        #expect(Self.refusal(request) == .soapActionSmuggled)
        let senders: [any StreamerHTTP] = [URLSessionHTTPClient(timeout: 3), URLSessionStreamerHTTP(timeout: 3)]
        for http in senders {
            do {
                _ = try await http.perform(request)
                Issue.record("sender sent a smuggled body")
            } catch {
                #expect((error as? EgressRefusal)?.rule == "soapaction-smuggled")
            }
        }
        #expect(server.received.isEmpty)
    }

    @Test func webhookBodyWithoutTheWordPasses() async throws {
        let server = try await FakeHTTPServer.start()
        defer { server.stop() }
        let spec = HTTPRequestSpec(method: "POST", url: "\(server.baseURL)/hook", body: "{\"scene\":\"late night\",\"level\":10}")
        try await URLSessionHTTPClient(timeout: 3).perform(spec)
        #expect(server.received.count == 1)
    }

    @Test func mixedCaseSoapActionBodyRefused() {
        for word in ["SoapAction", "SOAPACTION", "soapaction", "sOaPaCtIoN"] {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:9/hook")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{\"note\":\"\(word)\"}".utf8)
            #expect(Self.refusal(request) == .soapActionSmuggled)
        }
    }

    @Test func streamBodyRefused() throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:9/hook")!)
        request.httpMethod = "POST"
        request.httpBodyStream = InputStream(data: Data("{}".utf8))
        #expect(Self.refusal(request) == .soapActionSmuggled)
    }

    @Test func customButtonToAmpHostRefused() async throws {
        let server = try await FakeHTTPServer.start()
        defer { server.stop() }
        let (controller, defaults, suite) = makeController(ampHost: "127.0.0.1", http: URLSessionHTTPClient(timeout: 3))
        defer { defaults.removePersistentDomain(forName: suite) }
        controller.run(CustomButton(label: "x", actions: [.http(HTTPRequestSpec(method: "POST", url: "\(server.baseURL)/hook"))]))
        try await Task.sleep(for: .milliseconds(500))
        #expect(server.received.isEmpty)
        #expect(controller.lastError == Self.ampRefusal)
        controller.lastError = nil
        controller.run(CustomButton(label: "y", actions: [.http(HTTPRequestSpec(method: "POST", url: "http://127.0.0.1:38400/ctl"))]))
        try await Task.sleep(for: .milliseconds(500))
        #expect(controller.lastError == Self.ampRefusal)
    }

    @Test func refusedVolumeButtonIsRefusedBeforeAnyTask() async throws {
        let (controller, defaults, suite) = makeController(ampHost: "127.0.0.1", http: URLSessionHTTPClient(timeout: 3))
        defer { defaults.removePersistentDomain(forName: suite) }
        controller.run(CustomButton(label: "x", actions: [
            .amp(.setVolume(60)), .http(HTTPRequestSpec(method: "POST", url: "http://127.0.0.1:9/hook")),
        ]))
        #expect(controller.lastError == Self.ampRefusal)
        #expect(CustomButtonRunner.refusal(for: CustomButton(label: "y", actions: [.amp(.setVolume(60))]), ampHost: "127.0.0.1") == nil)
        #expect(CustomButtonRunner.refusal(for: CustomButton(label: "z", actions: [
            .http(HTTPRequestSpec(method: "POST", url: "http://127.0.0.1:9/hook")),
        ]), ampHost: nil) == nil)
    }

    @Test func customButtonElsewhereRuns() async throws {
        let server = try await FakeHTTPServer.start()
        defer { server.stop() }
        let (controller, defaults, suite) = makeController(ampHost: "192.0.2.1", http: URLSessionHTTPClient(timeout: 3))
        defer { defaults.removePersistentDomain(forName: suite) }
        controller.run(CustomButton(label: "x", actions: [.http(HTTPRequestSpec(method: "POST", url: "\(server.baseURL)/hook"))]))
        #expect(await waitUntil { server.received.count == 1 })
        #expect(controller.lastError == nil)
    }

    @Test func ampHostMatchNormalises() {
        #expect(HTTPRequestSpec(url: "http://AMP.Local.:8080/x").isAddressed(toHost: "amp.local"))
        #expect(HTTPRequestSpec(url: "http://[::1]:38400/").isAddressed(toHost: "::1"))
        #expect(HTTPRequestSpec(url: "http://[::1]:38400/").isAddressed(toHost: "[::1]"))
        #expect(!HTTPRequestSpec(url: "http://192.0.2.20:38400/").isAddressed(toHost: "192.0.2.2"))
        #expect(!HTTPRequestSpec(url: "not a url").isAddressed(toHost: "x"))
    }
}
