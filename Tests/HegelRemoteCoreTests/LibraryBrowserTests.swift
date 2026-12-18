import Foundation
import HegelFakeAmp
import HegelProtocol
import HegelStreamer
import Testing
@testable import HegelRemoteCore

@MainActor @Suite struct LibraryBrowserTests {
    static let h590Sink: [String] = ModelCapabilities.exactMatch("h590")!.streamer!.sinkProtocolInfo

    @MainActor struct Rig {
        let server: FakeMediaServer
        let settings: SettingsStore
        let browser: LibraryBrowser
        let saved: SavedMediaServer

        func page(_ objectID: String = "0") -> LibraryPage {
            browser.page(LibraryRoute(server: saved, objectID: objectID, title: objectID))
        }

        func loadAll(_ page: LibraryPage) async {
            while page.canLoadMore { await page.loadMore() }
        }
    }

    static func rig(options: FakeMediaServer.Options = .init(), rendererPort: UInt16? = nil,
                    sink: [String] = h590Sink, amp: AmpAddress? = AmpAddress(host: "127.0.0.1", port: 50001)) async throws -> Rig {
        let server = try await FakeMediaServer.start(options: options)
        let closed = try await MediaServersTests.closedPort()
        let table = [ModelCapabilities(
            modelID: "h590", controls: ModelCapabilities.allControls, volumeRange: 0...100, support: .verified, notes: "",
            streamer: StreamerSpec(input: 12, descriptionPort: Int(rendererPort ?? closed), descriptionPath: "/description.xml",
                                   airPlayInfoPort: 7000, sinkProtocolInfo: sink))]
        let settings = SettingsStore(defaults: makeDefaults())
        settings.ampAddress = amp
        let saved = SavedMediaServer(descriptionURL: server.descriptionURL.absoluteString, name: "Fixture Media Server")
        settings.mediaServers = [saved]
        let browser = LibraryBrowser(settings: settings, http: URLSessionHTTPClient(), capabilities: table)
        return Rig(server: server, settings: settings, browser: browser, saved: saved)
    }

    static func tracks(_ page: LibraryPage) -> [String: LibraryTrack] {
        var all: [String: LibraryTrack] = [:]
        for case .track(let track) in page.nodes { all[track.objectID] = track }
        return all
    }

    static func resource(_ protocolInfo: String, url: String = "http://127.0.0.1:1/x", attributes: String = "") -> DIDLResource {
        let xml = "<DIDL-Lite><item id=\"x\" parentID=\"0\"><res protocolInfo=\"\(protocolInfo)\" \(attributes)>\(url)</res></item></DIDL-Lite>"
        return DIDLLite.parse(xml)[0].resources[0]
    }

    @Test func lazyPaging250() async throws {
        let rig = try await Self.rig()
        defer { rig.server.stop() }
        let page = rig.page(FakeMediaServer.bigContainerID)
        #expect(rig.server.browseCalls.isEmpty)
        await page.loadMore()
        #expect(rig.server.browseCalls.count == 1 && page.nodes.count == 100 && page.canLoadMore && page.totalMatches == 250)
        await page.loadMore()
        await page.loadMore()
        #expect(rig.server.browseCalls.map(\.start) == [0, 100, 200])
        #expect(page.nodes.count == 250 && !page.canLoadMore)
        await page.loadMore()
        #expect(rig.server.browseCalls.count == 3)
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func concurrentLoadMoreIsOneRequest() async throws {
        let rig = try await Self.rig()
        defer { rig.server.stop() }
        let page = rig.page(FakeMediaServer.bigContainerID)
        async let first: Void = page.loadMore()
        async let second: Void = page.loadMore()
        _ = await (first, second)
        #expect(rig.server.browseCalls.count == 1 && page.nodes.count == 100)
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func shortPagesFollowNumberReturned() async throws {
        var options = FakeMediaServer.Options()
        options.maxReturned = 40
        let rig = try await Self.rig(options: options)
        defer { rig.server.stop() }
        let page = rig.page(FakeMediaServer.bigContainerID)
        await rig.loadAll(page)
        #expect(rig.server.browseCalls.count == 7 && page.nodes.count == 250)
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func mappingContainersAndTracks() async throws {
        let rig = try await Self.rig()
        defer { rig.server.stop() }
        let root = rig.page()
        await root.loadMore()
        guard case .container(let music) = root.nodes[0] else { Issue.record("not a container"); return }
        #expect(music.title == "Music" && music.childCount == 2)
        let one = rig.page("a-1")
        await one.loadMore()
        let tracks = Self.tracks(one)
        #expect(tracks["t-1-1"]?.subtitle == "Fixture Artist · Fixture Album One")
        #expect(tracks["t-1-1"]?.detail == "FLAC · 44.1 kHz · 2 ch · 3:10")
        #expect(tracks["t-1-1"]?.resource?.mime == "audio/flac")
        #expect(tracks["t-1-3"]?.unavailableReason == "The amplifier cannot play X-DSF.")
        #expect(tracks["t-1-3"]?.resource == nil && tracks["t-1-3"]?.detail == nil)
        let two = rig.page("a-2")
        await two.loadMore()
        #expect(Self.tracks(two)["t-2-3"]?.unavailableReason == "Not an audio track.")
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func deviceTextCleanedAndEmptyIDDropped() {
        let xml = """
        <DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <container id="" parentID="0"><dc:title>Dropped</dc:title></container>
        <container id="k" parentID="0"><dc:title>Evil\u{202E}Title\nline</dc:title></container>
        <item id="i" parentID="0"><upnp:class>object.item.audioItem</upnp:class></item></DIDL-Lite>
        """
        let nodes = LibraryBrowser.nodes(from: DIDLLite.parse(xml), sink: nil)
        #expect(nodes.count == 2)
        guard case .container(let container) = nodes[0], case .track(let track) = nodes[1] else { Issue.record("shape"); return }
        #expect(container.title == "EvilTitle line")
        #expect(track.title == "Untitled" && track.unavailableReason == "No streamable file on the server.")
    }

    @Test func egressSafeObjectIDs() async throws {
        let rig = try await Self.rig()
        defer { rig.server.stop() }
        let id = "c &'\"<é 1"
        let page = rig.page(id)
        await page.loadMore()
        #expect(page.error == nil)
        #expect(rig.server.browseCalls.last?.objectID == id)
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func pickerOriginalBeforeTranscode() {
        let mp3 = { (ci: Int) in Self.resource("http-get:*:audio/mpeg:DLNA.ORG_OP=01;DLNA.ORG_CI=\(ci)") }
        let flac = { (ci: Int) in Self.resource("http-get:*:audio/flac:DLNA.ORG_OP=01;DLNA.ORG_CI=\(ci)") }
        let sink = ResourcePicker.sink(Self.h590Sink)
        #expect(ResourcePicker.pick([mp3(1), flac(0)], sink: sink) == .resource(flac(0)))
        #expect(ResourcePicker.pick([flac(1), mp3(0)], sink: sink) == .resource(mp3(0)))
    }

    @Test func pickerLosslessFirstAmongOriginals() {
        let mp3 = Self.resource("http-get:*:audio/mpeg:*")
        let flac = Self.resource("http-get:*:audio/flac:*")
        #expect(ResourcePicker.pick([mp3, flac], sink: ResourcePicker.sink(Self.h590Sink)) == .resource(flac))
    }

    @Test func pickerUnsupportedAndNoSink() {
        let dsf = Self.resource("http-get:*:audio/x-dsf:*")
        #expect(ResourcePicker.pick([dsf], sink: ResourcePicker.sink(Self.h590Sink)) == .unavailable("The amplifier cannot play X-DSF."))
        #expect(ResourcePicker.pick([dsf], sink: nil) == .resource(dsf))
    }

    @Test func pickerNoStreamable() {
        let none = ResourcePick.unavailable("No streamable file on the server.")
        #expect(ResourcePicker.pick([Self.resource("rtsp-rtp-udp:*:audio/flac:*")], sink: nil) == none)
        #expect(ResourcePicker.pick([Self.resource("http-get:*:audio/flac:*", url: "file:///x.flac")], sink: nil) == none)
        #expect(ResourcePicker.pick([Self.resource("http-get:*:audio/flac:*", url: "")], sink: nil) == none)
    }

    @Test func pickerL16Rates() {
        #expect(ResourcePicker.sink(["http-get:*:audio/L16;rate=44100;channels=2:*"]) == [SinkFormat(mime: "audio/l16", rate: 44100, channels: 2)])
        let sink = ResourcePicker.sink(["http-get:*:audio/L16;rate=44100;channels=2:*"])
        let high = Self.resource("http-get:*:audio/L16;rate=96000;channels=2:*", attributes: "sampleFrequency=\"96000\" nrAudioChannels=\"2\"")
        let low = Self.resource("http-get:*:audio/L16;rate=44100;channels=2:*", attributes: "sampleFrequency=\"44100\" nrAudioChannels=\"2\"")
        #expect(ResourcePicker.pick([high], sink: sink) == .unavailable("The amplifier cannot play PCM."))
        #expect(ResourcePicker.pick([low], sink: sink) == .resource(low))
    }

    @Test func sinkFromRendererReadOnce() async throws {
        var options = FakeRenderer.Options()
        options.declaredWrites = []
        let renderer = try await FakeRenderer.start(options: options)
        let rig = try await Self.rig(rendererPort: renderer.port, sink: [])
        defer { renderer.stop(); rig.server.stop() }
        let one = rig.page("a-1")
        await one.loadMore()
        let two = rig.page("a-2")
        await two.loadMore()
        let reads = renderer.events.entries.filter { $0.line.hasPrefix("renderer received GetProtocolInfo") }
        #expect(reads.count == 1)
        #expect(Self.tracks(one)["t-1-3"]?.unavailableReason != nil)
        #expect(rig.browser.sinkNote == nil)
        #expect(renderer.undeclared.isEmpty && rig.server.undeclared.isEmpty)
    }

    @Test func sinkFallbackToModelRow() async throws {
        let rig = try await Self.rig()
        defer { rig.server.stop() }
        let page = rig.page("a-1")
        await page.loadMore()
        #expect(Self.tracks(page)["t-1-3"]?.unavailableReason != nil)
        #expect(Self.tracks(page)["t-1-2"]?.resource != nil)
        #expect(rig.browser.sinkNote == "Checked against the model's known formats: the amplifier's streamer did not answer.")
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func noStreamerNoFilter() async throws {
        let rig = try await Self.rig(amp: nil)
        defer { rig.server.stop() }
        let page = rig.page("a-1")
        await page.loadMore()
        #expect(Self.tracks(page)["t-1-3"]?.resource?.mime == "audio/x-dsf")
        #expect(rig.browser.sinkNote == "Playability not checked: no amplifier streamer is set up.")
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func ampMovedRefusesAtBrowse() async throws {
        let rig = try await Self.rig()
        defer { rig.server.stop() }
        rig.settings.ampAddress = AmpAddress(host: "127.0.0.1", port: rig.server.port)
        let page = rig.page()
        await page.loadMore()
        #expect(page.error == MediaServerRefusal.ampHost.description)
        #expect(rig.server.requestCount == 0)
        #expect(rig.server.undeclared.isEmpty)
    }

    @Test func readOnlySession() async throws {
        var options = FakeRenderer.Options()
        options.declaredWrites = []
        let renderer = try await FakeRenderer.start(options: options)
        let rig = try await Self.rig(rendererPort: renderer.port, sink: [])
        defer { renderer.stop(); rig.server.stop() }
        rig.settings.mediaServers = []
        #expect(await rig.browser.addServer(rig.saved.descriptionURL))
        for id in ["0", "c-music", "c-albums", "a-1", FakeMediaServer.bigContainerID] {
            await rig.loadAll(rig.page(id))
        }
        let received = renderer.events.entries.filter { $0.source == .renderer && $0.kind == .received }
        #expect(!received.isEmpty && received.allSatisfy { $0.text.hasPrefix("GetProtocolInfo") })
        #expect(rig.server.undeclared.isEmpty && renderer.undeclared.isEmpty)
        #expect(rig.server.requestCount == 2 + rig.server.browseCalls.count)
    }

    @Test func loadCeiling() async throws {
        let canned = try await CannedServer.start { _ in 100 }
        defer { canned.stop() }
        let page = canned.page(total: 1_000_000)
        var calls = 0
        while page.canLoadMore { await page.loadMore(); calls += 1 }
        #expect(calls == 50 && canned.browseCount == 50)
        #expect(page.nodes.count == LibraryBrowser.maxLoadedNodes)
        #expect(page.ceilingNote == "More items not shown (limit 5000).")
    }

    @Test func cancelledLoadMoreIsRetryable() async throws {
        let canned = try await CannedServer.start { _ in 100 }
        defer { canned.stop() }
        canned.replyDelay.value = 1.0
        let page = canned.page(total: 1000)
        let task = Task { await page.loadMore() }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await task.value
        #expect(page.error == nil && page.canLoadMore && page.nodes.isEmpty && !page.isLoading)
        canned.replyDelay.value = 0
        await page.loadMore()
        #expect(page.error == nil && page.nodes.count == 100)
    }

    @Test func emptyPageEndsPaging() async throws {
        let canned = try await CannedServer.start(emptyIDs: true) { _ in 100 }
        defer { canned.stop() }
        let page = canned.page(total: 1000)
        await page.loadMore()
        #expect(page.nodes.isEmpty && !page.canLoadMore && page.error == nil && page.loadCount == 1)
        await page.loadMore()
        #expect(canned.browseCount == 1)
    }

    @Test func emptyParsedSinkFallsBack() async throws {
        let renderer = try await FakeHTTPListener.start { request in
            if request.method == "GET" { return .init(status: 200, body: Data(Self.rendererDescription.utf8)) }
            return .init(status: 200, body: Data(Self.emptySinkReply.utf8))
        }
        let rig = try await Self.rig(rendererPort: renderer.port)
        defer { renderer.stop(); rig.server.stop() }
        let page = rig.page("a-1")
        await page.loadMore()
        #expect(renderer.received.contains { $0.method == "POST" })
        #expect(Self.tracks(page)["t-1-3"]?.unavailableReason != nil)
        #expect(Self.tracks(page)["t-1-2"]?.resource != nil)
        #expect(rig.browser.sinkNote == "Checked against the model's known formats: the amplifier's streamer did not answer.")
        #expect(rig.server.undeclared.isEmpty)
    }

    nonisolated static let rendererDescription = """
    <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device>\
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName>Canned renderer</friendlyName>\
    <serviceList><service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>\
    <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId><controlURL>/cm</controlURL>\
    <eventSubURL>/evt</eventSubURL></service></serviceList></device></root>
    """

    nonisolated static let emptySinkReply = """
    <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
    s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
    <u:GetProtocolInfoResponse xmlns:u="urn:schemas-upnp-org:service:ConnectionManager:1"><Source></Source>\
    <Sink>rtsp-rtp-udp:*:audio/x-none:*</Sink></u:GetProtocolInfoResponse></s:Body></s:Envelope>
    """

    @Test func unknownTotalPagesUntilShort() async throws {
        let canned = try await CannedServer.start { start in start < 200 ? 100 : 40 }
        defer { canned.stop() }
        let page = canned.page(total: 0)
        await page.loadMore()
        #expect(page.canLoadMore)
        while page.canLoadMore { await page.loadMore() }
        #expect(canned.browseCount == 3 && page.nodes.count == 240)
    }
}

/// A loopback media server whose every Browse reports `total` and returns `count(start)` audio items.
private final class CannedServer: @unchecked Sendable {
    let listener: FakeHTTPListener
    let settings: SettingsStore
    let browser: LibraryBrowser
    let saved: SavedMediaServer

    private init(listener: FakeHTTPListener, settings: SettingsStore, browser: LibraryBrowser, saved: SavedMediaServer) {
        self.listener = listener
        self.settings = settings
        self.browser = browser
        self.saved = saved
    }

    @MainActor static func start(emptyIDs: Bool = false, count: @escaping @Sendable (Int) -> Int) async throws -> CannedServer {
        let total = TotalBox()
        let delay = DelayBox()
        let listener = try await FakeHTTPListener.start { request in
            if request.method == "GET" { return .init(status: 200, body: Data(description.utf8)) }
            if delay.value > 0 { Thread.sleep(forTimeInterval: delay.value) }
            let body = String(decoding: request.body, as: UTF8.self)
            let start = body.components(separatedBy: "<StartingIndex>").dropFirst().first?
                .components(separatedBy: "</StartingIndex>").first.flatMap { Int($0) } ?? 0
            return .init(status: 200, body: Data(browseReply(returned: count(start), total: total.value, emptyIDs: emptyIDs).utf8))
        }
        let settings = SettingsStore(defaults: makeDefaults())
        let saved = SavedMediaServer(descriptionURL: "\(listener.baseURL)/d.xml", name: "Canned")
        settings.mediaServers = [saved]
        let browser = LibraryBrowser(settings: settings, http: URLSessionHTTPClient())
        let server = CannedServer(listener: listener, settings: settings, browser: browser, saved: saved)
        server.total = total
        server.replyDelay = delay
        return server
    }

    private final class TotalBox: @unchecked Sendable { var value = 0 }
    final class DelayBox: @unchecked Sendable { var value: TimeInterval = 0 }
    var replyDelay = DelayBox()
    private var total = TotalBox()

    @MainActor func page(total value: Int) -> LibraryPage {
        total.value = value
        return browser.page(LibraryRoute(server: saved, objectID: "big", title: "big"))
    }

    var browseCount: Int { listener.received.filter { $0.method == "POST" }.count }
    func stop() { listener.stop() }

    static let description = """
    <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device>\
    <deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType><friendlyName>Canned</friendlyName>\
    <serviceList><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>\
    <serviceId>urn:upnp-org:serviceId:ContentDirectory</serviceId><controlURL>/ctl</controlURL>\
    <eventSubURL>/evt</eventSubURL></service></serviceList></device></root>
    """

    static func browseReply(returned: Int, total: Int, emptyIDs: Bool = false) -> String {
        let items = (0..<returned).map { n in
            emptyIDs ? "<container id=\"\" parentID=\"big\"><dc:title>E</dc:title><upnp:class>object.container</upnp:class></container>" :
            "<item id=\"i\(n)\" parentID=\"big\"><dc:title>T</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class></item>"
        }.joined()
        let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">\(items)</DIDL-Lite>"
        let escaped = didl.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        return "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>"
            + "<u:BrowseResponse xmlns:u=\"urn:schemas-upnp-org:service:ContentDirectory:1\"><Result>\(escaped)</Result>"
            + "<NumberReturned>\(returned)</NumberReturned><TotalMatches>\(total)</TotalMatches><UpdateID>1</UpdateID>"
            + "</u:BrowseResponse></s:Body></s:Envelope>"
    }
}
