import Foundation
import Testing
@testable import HegelStreamer

@Suite struct BrowseTests {
    static let descURL = URL(string: "http://192.0.2.30:32469/DeviceDescription.xml")!
    static let control = "http://192.0.2.30:32469/ctl/cds"
    static let cds = "urn:schemas-upnp-org:service:ContentDirectory:1"

    static func description(deviceType: String = "urn:schemas-upnp-org:device:MediaServer:1", contentDirectory: Bool = true,
                            controlURL: String = "/ctl/cds") -> Data {
        let cd = contentDirectory ? "<service><serviceType>\(cds)</serviceType><serviceId>urn:upnp-org:serviceId:ContentDirectory</serviceId>"
            + "<controlURL>\(controlURL)</controlURL><eventSubURL>/evt/cds</eventSubURL></service>" : ""
        return Data("""
        <root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>\(deviceType)</deviceType>\
        <friendlyName>Test Media Server</friendlyName><serviceList>\(cd)\
        <service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><serviceId>y</serviceId><controlURL>/ctl/cm</controlURL></service>\
        <service><serviceType>urn:microsoft.com:service:X_MS_MediaReceiverRegistrar:1</serviceType><serviceId>z</serviceId><controlURL>/ctl/reg</controlURL></service>\
        </serviceList></device></root>
        """.utf8)
    }

    /// Literal and pre-escaped: not built with SOAP.escape or Fixture.soapResponse, so the codec and the fixture share no author.
    static let rootPage = Data("""
    <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>\
    <u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">\
    <Result>&lt;DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"&gt;\
    &lt;container id="c-music" parentID="0" childCount="7" restricted="1"&gt;&lt;dc:title&gt;Music&lt;/dc:title&gt;&lt;upnp:class&gt;object.container&lt;/upnp:class&gt;&lt;/container&gt;\
    &lt;container id="c-video" parentID="0" restricted="1"&gt;&lt;dc:title&gt;Video&lt;/dc:title&gt;&lt;upnp:class&gt;object.container&lt;/upnp:class&gt;&lt;/container&gt;\
    &lt;item id="t-0001" parentID="0" restricted="1"&gt;&lt;dc:title&gt;Track 1&lt;/dc:title&gt;&lt;upnp:class&gt;object.item.audioItem.musicTrack&lt;/upnp:class&gt;\
    &lt;res duration="0:03:10.000" bitrate="370250" sampleFrequency="96000" nrAudioChannels="2" protocolInfo="http-get:*:audio/flac:DLNA.ORG_OP=01"&gt;http://192.0.2.30:32469/object/t-0001/file.flac&lt;/res&gt;&lt;/item&gt;\
    &lt;/DIDL-Lite&gt;</Result>\
    <NumberReturned>3</NumberReturned><TotalMatches>3</TotalMatches><UpdateID>7</UpdateID></u:BrowseResponse></s:Body></s:Envelope>
    """.utf8)

    static func response(_ inner: String) -> Data {
        Data("""
        <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>\
        <u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">\(inner)</u:BrowseResponse></s:Body></s:Envelope>
        """.utf8)
    }

    static func stub(_ body: Data = rootPage, description: Data = description(), control: String = control) -> StubHTTP {
        StubHTTP([descURL.absoluteString: (200, description), control: (200, body)])
    }

    static func reader(_ http: StubHTTP, trace: (@Sendable (String, Data) -> Void)? = nil) -> MediaServerReader {
        MediaServerReader(descriptionURL: descURL, http: http, trace: trace)
    }

    static func postBody(_ http: StubHTTP) async throws -> String {
        let post = try #require(await http.requests.last)
        return String(decoding: post.httpBody ?? Data(), as: UTF8.self)
    }

    @Test func browseEnvelope() async throws {
        let http = Self.stub()
        _ = try await Self.reader(http).browseChildren(of: "0")
        let post = try #require(await http.requests.last)
        #expect(post.url?.absoluteString == Self.control)
        #expect(post.httpMethod == "POST")
        #expect(post.value(forHTTPHeaderField: "SOAPACTION") == "\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"")
        #expect(try await Self.postBody(http).contains(
            "<ObjectID>0</ObjectID><BrowseFlag>BrowseDirectChildren</BrowseFlag><Filter>*</Filter><StartingIndex>0</StartingIndex><RequestedCount>50</RequestedCount><SortCriteria></SortCriteria>"))
    }

    @Test func rootPage() async throws {
        let page = try await Self.reader(Self.stub()).browseChildren(of: "0")
        #expect(page.objects.map(\.id) == ["c-music", "c-video", "t-0001"])
        #expect(page.objects.map(\.isContainer) == [true, true, false])
        #expect(page.objects.allSatisfy { $0.parentID == "0" })
        #expect(page.objects[0].childCount == 7)
        #expect(page.objects[1].childCount == nil)
        #expect(page.objects[2].upnpClass == "object.item.audioItem.musicTrack")
        #expect(FormatLine.make(try #require(page.objects[2].resources.first)) == "FLAC · 96 kHz · 2 ch")
        #expect(page.numberReturned == 3 && page.totalMatches == 3 && page.updateID == 7)
    }

    @Test func pageBeyondFirst() async throws {
        let body = Self.response("<Result>&lt;DIDL-Lite&gt;&lt;container id=\"a\" parentID=\"0\"&gt;&lt;dc:title&gt;Album A&lt;/dc:title&gt;&lt;/container&gt;"
            + "&lt;container id=\"c-albums\" parentID=\"0\"&gt;&lt;dc:title&gt;Album B&lt;/dc:title&gt;&lt;/container&gt;&lt;/DIDL-Lite&gt;</Result>"
            + "<NumberReturned>2</NumberReturned><TotalMatches>1500</TotalMatches><UpdateID>1</UpdateID>")
        let http = Self.stub(body)
        let page = try await Self.reader(http).browseChildren(of: "0", start: 100, count: 2)
        #expect(try await Self.postBody(http).contains("<StartingIndex>100</StartingIndex><RequestedCount>2</RequestedCount>"))
        #expect(page.totalMatches == 1500)
        #expect(page.objects.count == 2)
    }

    @Test func doubleEscapedTitleDecodesOnce() async throws {
        let body = Self.response("<Result>&lt;DIDL-Lite&gt;&lt;item id=\"t\" parentID=\"0\"&gt;&lt;dc:title&gt;Rock &amp;amp; Roll&lt;/dc:title&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;</Result>"
            + "<NumberReturned>1</NumberReturned><TotalMatches>1</TotalMatches>")
        let page = try await Self.reader(Self.stub(body)).browseChildren(of: "0")
        #expect(page.objects.first?.title == "Rock & Roll")
        #expect(page.updateID == nil)
    }

    @Test func metadataBrowse() async throws {
        let http = Self.stub()
        let object = try await Self.reader(http).browseMetadata(of: "c-music")
        #expect(try await Self.postBody(http).contains(
            "<ObjectID>c-music</ObjectID><BrowseFlag>BrowseMetadata</BrowseFlag><Filter>*</Filter><StartingIndex>0</StartingIndex><RequestedCount>0</RequestedCount><SortCriteria></SortCriteria>"))
        #expect(object?.id == "c-music")
    }

    @Test func rendererDescriptionRejected() async throws {
        let http = Self.stub(description: Self.description(deviceType: "urn:schemas-upnp-org:device:MediaRenderer:1"))
        await #expect(throws: StreamerError.wrongDeviceType("urn:schemas-upnp-org:device:MediaRenderer:1")) {
            try await Self.reader(http).browseChildren(of: "0")
        }
        let requests = await http.requests
        #expect(requests.count == 1 && requests[0].httpMethod == "GET")
    }

    @Test func missingContentDirectory() async throws {
        let http = Self.stub(description: Self.description(contentDirectory: false))
        await #expect(throws: StreamerError.missingService("ContentDirectory")) { try await Self.reader(http).browseChildren(of: "0") }
    }

    @Test func crossOriginContentDirectoryDropped() async throws {
        let http = Self.stub(description: Self.description(controlURL: "http://192.0.2.99/ctl/cds"))
        await #expect(throws: StreamerError.missingService("ContentDirectory")) { try await Self.reader(http).browseChildren(of: "0") }
        #expect(await http.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func argumentsValidatedBeforeAnyRequest() async throws {
        let cases: [(String, String, Int, Int)] = [
            ("count", "0", 0, 0), ("count", "0", 0, 101), ("count", "0", 0, -1), ("start", "0", -1, 10),
            ("objectID", "", 0, 10), ("objectID", "a\u{1}b", 0, 10), ("objectID", String(repeating: "a", count: 1025), 0, 10),
            ("objectID", "a\u{7F}b", 0, 10),
        ]
        for (field, id, start, count) in cases {
            let http = Self.stub()
            await #expect(throws: StreamerError.malformed(field)) { try await Self.reader(http).browseChildren(of: id, start: start, count: count) }
            #expect(await http.requests.isEmpty)
        }
        let http = Self.stub()
        await #expect(throws: StreamerError.malformed("objectID")) { try await Self.reader(http).browseMetadata(of: "") }
        #expect(await http.requests.isEmpty)
    }

    @Test func objectIDEscapedOnce() async throws {
        let http = Self.stub()
        _ = try await Self.reader(http).browseChildren(of: "a&b<c")
        let body = try await Self.postBody(http)
        #expect(body.contains("<ObjectID>a&amp;b&lt;c</ObjectID>"))
        #expect(!body.contains("&amp;amp;"))
    }

    @Test func nestingDepthIsCapped() {
        func nested(_ depth: Int) -> Data {
            Data((String(repeating: "<a>", count: depth) + String(repeating: "</a>", count: depth)).utf8)
        }
        #expect(XMLNode.parse(nested(XMLNode.maxDepth)) != nil)
        #expect(XMLNode.parse(nested(XMLNode.maxDepth + 1)) == nil)
    }

    @Test func hostileNestingDoesNotCrashBrowse() async throws {
        let depth = 50_000
        let deepResult = String(repeating: "&lt;a&gt;", count: depth) + String(repeating: "&lt;/a&gt;", count: depth)
        let page = try await Self.reader(Self.stub(Self.response(
            "<Result>\(deepResult)</Result><NumberReturned>0</NumberReturned><TotalMatches>0</TotalMatches>"
        ))).browseChildren(of: "0")
        #expect(page.objects.isEmpty)
        let deepBody = Data((String(repeating: "<a>", count: depth) + String(repeating: "</a>", count: depth)).utf8)
        await #expect(throws: (any Error).self) { try await Self.reader(Self.stub(deepBody)).browseChildren(of: "0") }
    }

    @Test func malformedCounts() async throws {
        func run(_ inner: String) async throws -> BrowseResult {
            try await Self.reader(Self.stub(Self.response(inner))).browseChildren(of: "0")
        }
        let result = "<Result>&lt;DIDL-Lite/&gt;</Result>"
        await #expect(throws: StreamerError.malformed("NumberReturned")) { try await run(result + "<NumberReturned>x</NumberReturned><TotalMatches>1</TotalMatches>") }
        await #expect(throws: StreamerError.malformed("TotalMatches")) { try await run(result + "<NumberReturned>1</NumberReturned>") }
        await #expect(throws: StreamerError.malformed("NumberReturned")) { try await run(result + "<NumberReturned>-1</NumberReturned><TotalMatches>1</TotalMatches>") }
    }

    @Test func missingResult() async throws {
        let body = Self.response("<NumberReturned>1</NumberReturned><TotalMatches>1</TotalMatches>")
        await #expect(throws: StreamerError.malformed("Result")) { try await Self.reader(Self.stub(body)).browseChildren(of: "0") }
    }

    @Test func oversizedBrowseBody() async throws {
        let http = Self.stub(Data(repeating: 0x20, count: maxBodyBytes + 1))
        await #expect(throws: StreamerError.bodyTooLarge) { try await Self.reader(http).browseChildren(of: "0") }
    }

    @Test func traceOrder() async throws {
        let log = TraceLog()
        _ = try await Self.reader(Self.stub(), trace: { log.add($0, $1) }).browseChildren(of: "0")
        #expect(log.all.map(\.0) == ["description", "Browse"])
    }

    @Test func readActionBrowse() {
        #expect(ReadAction.browse.rawValue == "Browse")
        #expect(ReadAction.browse.serviceKind == "ContentDirectory")
    }

    @Test func descriptionFetchedOnceForMediaServer() async throws {
        let http = Self.stub()
        let reader = Self.reader(http)
        _ = try await reader.browseChildren(of: "0")
        _ = try await reader.browseChildren(of: "c-music")
        #expect(await http.requests.filter { $0.httpMethod == "GET" }.count == 1)
    }

    @Test func nextStartRule() {
        func page(returned: Int, total: Int) -> BrowseResult {
            BrowseResult(objects: [], numberReturned: returned, totalMatches: total, updateID: nil)
        }
        #expect(page(returned: 100, total: 250).nextStart(after: 0) == 100)
        #expect(page(returned: 100, total: 250).nextStart(after: 100) == 200)
        #expect(page(returned: 50, total: 250).nextStart(after: 200) == nil)
        #expect(page(returned: 0, total: 250).nextStart(after: 0) == nil)
        #expect(page(returned: 3, total: 3).nextStart(after: 0) == nil)
        #expect(page(returned: 40, total: 250).nextStart(after: 0) == 40)
    }

    @Test func numberReturnedMustMatchParsedObjects() async throws {
        let twoItems = "&lt;DIDL-Lite&gt;&lt;item id=\"a\" parentID=\"0\"&gt;&lt;dc:title&gt;A&lt;/dc:title&gt;&lt;/item&gt;"
            + "&lt;item id=\"b\" parentID=\"0\"&gt;&lt;dc:title&gt;B&lt;/dc:title&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;"
        let mismatch = Self.response("<Result>\(twoItems)</Result><NumberReturned>3</NumberReturned><TotalMatches>3</TotalMatches>")
        await #expect(throws: StreamerError.malformed("NumberReturned")) { try await Self.reader(Self.stub(mismatch)).browseChildren(of: "0") }
        let notXML = Self.response("<Result>not xml</Result><NumberReturned>3</NumberReturned><TotalMatches>3</TotalMatches>")
        await #expect(throws: StreamerError.malformed("NumberReturned")) { try await Self.reader(Self.stub(notXML)).browseChildren(of: "0") }
    }

    @Test func mediaServerDescriptionAccepted() async throws {
        let http = Self.stub()
        let description = try await Self.reader(http).mediaServerDescription()
        #expect(description.friendlyName == "Test Media Server")
        let requests = await http.requests
        #expect(requests.count == 1 && requests[0].httpMethod == "GET")
    }

    @Test func mediaServerDescriptionRejectsRenderer() async throws {
        let http = Self.stub(description: Self.description(deviceType: "urn:schemas-upnp-org:device:MediaRenderer:1"))
        await #expect(throws: StreamerError.wrongDeviceType("urn:schemas-upnp-org:device:MediaRenderer:1")) {
            try await Self.reader(http).mediaServerDescription()
        }
        #expect(await http.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func mediaServerDescriptionNeedsContentDirectory() async throws {
        let http = Self.stub(description: Self.description(contentDirectory: false))
        await #expect(throws: StreamerError.missingService("ContentDirectory")) { try await Self.reader(http).mediaServerDescription() }
    }
}
