import Foundation
import Testing
@testable import HegelStreamer

enum Fixture {
    static let avt = "urn:schemas-upnp-org:service:AVTransport:1"

    static func soapResponse(_ action: String, _ fields: [(String, String)]) -> Data {
        let body = fields.map { "<\($0.0)>\(SOAP.escape($0.1))</\($0.0)>" }.joined()
        return Data("""
        <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>\
        <u:\(action)Response xmlns:u="\(avt)">\(body)</u:\(action)Response></s:Body></s:Envelope>
        """.utf8)
    }

    static let faultBody = Data("""
    <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode>\
    <faultstring>UPnPError</faultstring><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">\
    <errorCode>701</errorCode><errorDescription>Transition not available</errorDescription></UPnPError></detail>\
    </s:Fault></s:Body></s:Envelope>
    """.utf8)

    static let flacRes = """
    <res duration="0:05:12.000" bitrate="370250" sampleFrequency="96000" nrAudioChannels="2" \
    protocolInfo="http-get:*:audio/flac:DLNA.ORG_OP=01;DLNA.ORG_FLAGS=01700000000000000000000000000000">http://192.0.2.20/a.flac</res>
    """

    static func didl(_ inner: String) -> String {
        "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">\(inner)</DIDL-Lite>"
    }

    static func description(urlBase: String? = nil, control: String = "/ctl/avt", embedded: Bool = false) -> Data {
        let base = urlBase.map { "<URLBase>\($0)</URLBase>" } ?? ""
        let avt = "<service><serviceType>\(Fixture.avt)</serviceType><serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>"
            + "<controlURL>\(control)</controlURL><eventSubURL>/evt/avt</eventSubURL></service>"
        let inner = embedded ? "<deviceList><device><deviceType>urn:x:device:Sub:1</deviceType><serviceList>\(avt)</serviceList></device></deviceList>"
                             : "<serviceList>\(avt)</serviceList>"
        return Data("""
        <root xmlns="urn:schemas-upnp-org:device-1-0">\(base)<device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>\
        <friendlyName>Test Renderer</friendlyName><manufacturer>Maker</manufacturer><modelName>Model</modelName>\(inner)</device></root>
        """.utf8)
    }
}

@Suite struct CodecTests {
    @Test func envelopeIsExact() {
        let data = SOAP.envelope(serviceType: Fixture.avt, action: "GetTransportInfo", arguments: [("InstanceID", "0")])
        let expected = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>"
            + "<u:GetTransportInfo xmlns:u=\"\(Fixture.avt)\"><InstanceID>0</InstanceID></u:GetTransportInfo></s:Body></s:Envelope>"
        #expect(String(decoding: data, as: UTF8.self) == expected)
    }

    @Test func argumentsAreEscapedOnce() {
        let value = "<DIDL-Lite><item><dc:title>A & \"B\"</dc:title></item></DIDL-Lite>"
        let xml = String(decoding: SOAP.envelope(serviceType: Fixture.avt, action: "X", arguments: [("M", value)]), as: UTF8.self)
        #expect(xml.contains("&lt;DIDL-Lite&gt;&lt;item&gt;&lt;dc:title&gt;A &amp; &quot;B&quot;"))
        #expect(!xml.contains("&amp;amp;"))
    }

    @Test func transportStates() throws {
        for (raw, state) in [("PLAYING", TransportState.playing), ("PAUSED_PLAYBACK", .paused), ("NO_MEDIA_PRESENT", .noMedia)] {
            let fields = try SOAP.parseResponse(Fixture.soapResponse("GetTransportInfo", [("CurrentTransportState", raw)]), action: "GetTransportInfo")
            #expect(TransportInfo(fields: fields).state == state)
        }
        #expect(TransportState("FOO") == .other("FOO"))
    }

    @Test func faultParses() throws {
        let fault = try #require(SOAP.parseFault(Fixture.faultBody))
        #expect(fault.upnpErrorCode == 701)
        #expect(fault.upnpErrorDescription == "Transition not available")
        #expect(throws: StreamerError.soapFault(fault)) { try SOAP.parseResponse(Fixture.faultBody, action: "GetTransportInfo") }
    }

    @Test func mediaInfoWithEscapedDIDL() throws {
        let item = Fixture.didl("<item id=\"1\" parentID=\"0\"><dc:title>Song &amp; Dance</dc:title><upnp:artist>Artist</upnp:artist>\(Fixture.flacRes)</item>")
        let fields = try SOAP.parseResponse(Fixture.soapResponse("GetMediaInfo", [
            ("NrTracks", "1"), ("CurrentURI", "http://192.0.2.20/a.flac"), ("CurrentURIMetaData", item)]), action: "GetMediaInfo")
        let info = MediaInfo(fields: fields)
        #expect(info.metadata?.title == "Song & Dance")
        #expect(info.metadata?.artist == "Artist")
        #expect(info.metadata?.resources.count == 1)
        #expect(info.currentURI == "http://192.0.2.20/a.flac")
    }

    @Test func notImplementedAndEmptyAreNil() {
        let a = MediaInfo(fields: ["CurrentURIMetaData": "NOT_IMPLEMENTED", "CurrentURI": ""])
        let b = MediaInfo(fields: ["CurrentURIMetaData": "", "CurrentURI": "NOT_IMPLEMENTED"])
        #expect(a.metadata == nil && a.currentURI == nil && b.metadata == nil && b.currentURI == nil)
    }

    @Test func hms() {
        #expect(HMS.parse("0:05:12.000") == 312)
        #expect(HMS.parse("1:02:03") == 3723)
        #expect(HMS.parse("00:00:00") == 0)
        #expect(HMS.parse("NOT_IMPLEMENTED") == nil)
        #expect(HMS.parse("") == nil)
    }

    @Test func itemWithoutResHasNoResources() {
        let objects = DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\"><dc:title>x</dc:title></item>"))
        #expect(objects.count == 1 && objects[0].resources.isEmpty)
    }

    @Test func flacResource() throws {
        let res = try #require(DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\"><dc:title>x</dc:title>\(Fixture.flacRes)</item>")).first?.resources.first)
        #expect(res.mime == "audio/flac")
        #expect(res.durationSeconds == 312)
        #expect(FormatLine.make(res) == "FLAC · 96 kHz · 2 ch")
    }

    @Test func flacBitDepthAndCDRate() throws {
        var res: DIDLResource
        let bits = Fixture.flacRes.replacingOccurrences(of: "bitrate=", with: "bitsPerSample=\"24\" bitrate=")
        res = try #require(DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\">\(bits)</item>")).first?.resources.first)
        #expect(FormatLine.make(res) == "FLAC · 24-bit / 96 kHz · 2 ch")
        let cd = Fixture.flacRes.replacingOccurrences(of: "96000", with: "44100")
        res = try #require(DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\">\(cd)</item>")).first?.resources.first)
        #expect(FormatLine.make(res) == "FLAC · 44.1 kHz · 2 ch")
    }

    @Test func mp3Line() throws {
        let with = "<res bitrate=\"40000\" protocolInfo=\"http-get:*:audio/mpeg:*\">u</res>"
        let without = "<res protocolInfo=\"http-get:*:audio/mpeg:*\">u</res>"
        let a = try #require(DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\">\(with)</item>")).first?.resources.first)
        let b = try #require(DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\">\(without)</item>")).first?.resources.first)
        #expect(FormatLine.make(a) == "MP3 · 320 kbps")
        #expect(FormatLine.make(b) == "MP3")
    }

    @Test func entitiesDecodeOnce() {
        let objects = DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\"><dc:title>a &amp;amp; b &lt;c&gt;</dc:title></item>"))
        #expect(objects.first?.title == "a &amp; b <c>")
    }

    @Test func bareNamespacesParse() {
        let objects = DIDLLite.parse("<DIDL-Lite><item id=\"1\" parentID=\"0\"><dc:title>x</dc:title></item></DIDL-Lite>")
        #expect(objects.first?.title == "x")
    }

    @Test func containerChildCount() {
        let objects = DIDLLite.parse(Fixture.didl("<container id=\"c\" parentID=\"0\" childCount=\"12\"><dc:title>Albums</dc:title></container>"))
        #expect(objects.first?.isContainer == true && objects.first?.childCount == 12)
    }

    @Test func descriptionWithURLBase() throws {
        let from = URL(string: "http://192.0.2.10:38400/description.xml")!
        let d = try DeviceDescription.parse(Fixture.description(urlBase: "http://192.0.2.11:9000/"), fetchedFrom: from)
        #expect(d.service("AVTransport")?.controlURL.absoluteString == "http://192.0.2.11:9000/ctl/avt")
        #expect(d.friendlyName == "Test Renderer")
    }

    @Test func descriptionResolvesAgainstFetchURL() throws {
        let from = URL(string: "http://192.0.2.10:38400/description.xml")!
        let d = try DeviceDescription.parse(Fixture.description(), fetchedFrom: from)
        #expect(d.service("AVTransport")?.controlURL.absoluteString == "http://192.0.2.10:38400/ctl/avt")
        let abs = try DeviceDescription.parse(Fixture.description(control: "http://192.0.2.99:1/c"), fetchedFrom: from)
        #expect(abs.service("AVTransport")?.controlURL.absoluteString == "http://192.0.2.99:1/c")
    }

    @Test func embeddedDeviceServiceFound() throws {
        let d = try DeviceDescription.parse(Fixture.description(embedded: true), fetchedFrom: URL(string: "http://192.0.2.10/d.xml")!)
        #expect(d.service("AVTransport") != nil)
    }

    @Test func nonDeviceXML() {
        #expect(throws: StreamerError.notADevice) {
            try DeviceDescription.parse(Data("<html><body/></html>".utf8), fetchedFrom: URL(string: "http://192.0.2.10/d.xml")!)
        }
    }

    @Test func airPlayPlist() throws {
        func plist(_ d: [String: Any]) throws -> Data { try PropertyListSerialization.data(fromPropertyList: d, format: .binary, options: 0) }
        #expect(AirPlayInfo.parse(plist: try plist(["statusFlags": 2052, "model": "Test1,1"]))?.sessionHint == true)
        #expect(AirPlayInfo.parse(plist: try plist(["statusFlags": 4]))?.sessionHint == false)
        #expect(AirPlayInfo.parse(plist: try plist(["model": "x"])) == nil)
        #expect(AirPlayInfo.parse(plist: Data("not a plist".utf8)) == nil)
    }

    @Test func l16MimeStripsParameters() throws {
        let res = "<res protocolInfo=\"http-get:*:audio/L16;rate=44100;channels=2:DLNA.ORG_PN=LPCM\">u</res>"
        let r = try #require(DIDLLite.parse(Fixture.didl("<item id=\"1\" parentID=\"0\">\(res)</item>")).first?.resources.first)
        #expect(r.mime == "audio/l16")
        #expect(FormatLine.make(r) == "PCM")
    }
}
