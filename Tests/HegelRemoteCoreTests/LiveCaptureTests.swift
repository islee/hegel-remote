// LiveCaptureTests.swift: the real renderer's own bytes as a test fixture, and the proof the seam reads them.
//
// What was captured: capture A, 2026-12-17T23:18:27Z, repo e6903b2, renderer state NO_MEDIA_PRESENT (idle),
//   by `hegelctl upnp status --url <amp>:38400/description.xml --airplay-info <amp>:7000/info --json --raw` plus
//   a GET of `<amp>:7000/info` (read-only; no TCP 50001). Source: the coordinator's capture directory
//   (`MANIFEST.txt`, `SHA256SUMS`); `fixtureBytesMatchTheManifest` pins every literal to its hash.
//   Capture B, 2026-12-18T02:51:12Z, repo e176e9d, renderer state PLAYING, same command; its DIDL is the real
//   device's. B shows the AirPlay hint off (statusFlags 4) during UPnP play, so it does not decide the poll order;
//   that is guarded by the fake-renderer test `playingWithDIDLFillsTheCardOverTheHint`.
// Sanitising rules: sanitised: no LAN address, serial, UDN or MAC-like id; library text replaced by placeholders.
//   The amp's address became 192.0.2.10, uuid and serial zeros, friendlyName H590, `/info` keeps only model,
//   statusFlags, sourceVersion and name. Namespace URIs are kept as captured.
import CryptoKit
import Foundation
import HegelRemoteCore
import HegelStreamer
import Testing

/// Each constant is the file's bytes verbatim (LF endings, no final newline).
enum LiveCapture {
    static let aDescription = #"""
<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:qq="http://www.tencent.com">
 <specVersion>
  <major>1</major>
  <minor>0</minor>
 </specVersion>
 <device>
  <dlna:X_DLNADOC xmlns:dlna="urn:schemas-dlna-org:device-1-0">DMR-1.50</dlna:X_DLNADOC>
  <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
  <friendlyName>H590</friendlyName>
  <manufacturer>Hegel</manufacturer>
  <manufacturerURL>http://www.hegel.com</manufacturerURL>
  <modelDescription>H590</modelDescription>
  <modelName>H590</modelName>
  <modelNumber>1.0</modelNumber>
  <modelURL>http://www.hegel.com</modelURL>
  <serialNumber>0000</serialNumber>
  <UDN>uuid:00000000-0000-0000-0000-000000000000</UDN>
  <presentationURL>http://192.0.2.10</presentationURL>
  <serviceList>
   <service>
    <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
    <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
    <SCPDURL>/RenderingControl.xml</SCPDURL>
    <controlURL>/RenderingControl</controlURL>
    <eventSubURL>/RenderingControl/eventSub</eventSubURL>
   </service>
   <service>
    <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
    <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
    <SCPDURL>/AVTransport.xml</SCPDURL>
    <controlURL>/AVTransport</controlURL>
    <eventSubURL>/AVTransport/eventSub</eventSubURL>
   </service>
   <service>
    <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
    <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>
    <SCPDURL>/ConnectionManager.xml</SCPDURL>
    <controlURL>/ConnectionManager</controlURL>
    <eventSubURL>/ConnectionManager/eventSub</eventSubURL>
   </service>
  </serviceList>
 </device>
 <URLBase>http://192.0.2.10:38400</URLBase>
</root>
"""#

    static let aGetTransportInfo = #"""
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
 <s:Body>
  <u:GetTransportInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
   <CurrentTransportState>NO_MEDIA_PRESENT</CurrentTransportState>
   <CurrentTransportStatus>OK</CurrentTransportStatus>
   <CurrentSpeed>1</CurrentSpeed>
  </u:GetTransportInfoResponse>
 </s:Body>
</s:Envelope>
"""#

    static let aGetMediaInfo = #"""
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
 <s:Body>
  <u:GetMediaInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
   <NrTracks>0</NrTracks>
   <MediaDuration>00:00:00</MediaDuration>
   <CurrentURI></CurrentURI>
   <CurrentURIMetaData></CurrentURIMetaData>
   <NextURI></NextURI>
   <NextURIMetaData></NextURIMetaData>
   <PlayMedium>NONE</PlayMedium>
   <RecordMedium>NOT_IMPLEMENTED</RecordMedium>
   <WriteStatus>NOT_IMPLEMENTED</WriteStatus>
  </u:GetMediaInfoResponse>
 </s:Body>
</s:Envelope>
"""#

    static let aGetPositionInfo = #"""
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
 <s:Body>
  <u:GetPositionInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
   <Track>0</Track>
   <TrackDuration>00:00:00</TrackDuration>
   <TrackMetaData></TrackMetaData>
   <TrackURI></TrackURI>
   <RelTime>00:00:00</RelTime>
   <AbsTime>00:00:00</AbsTime>
   <RelCount>0</RelCount>
   <AbsCount>2147483647</AbsCount>
  </u:GetPositionInfoResponse>
 </s:Body>
</s:Envelope>
"""#

    static let aInfoPlist = #"""
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>model</key>
	<string>H590</string>
	<key>name</key>
	<string>H590</string>
	<key>sourceVersion</key>
	<string>366.0</string>
	<key>statusFlags</key>
	<integer>2052</integer>
</dict>
</plist>
"""#

    static let aStatusJSON = #"""
{"airplayHint": "on", "album": null, "artist": null, "durationSeconds": 0, "format": null, "positionSeconds": 0, "state": "NO_MEDIA_PRESENT", "statusFlags": 2052, "title": null, "uriHost": null}
"""#

    static let bDescription = #"""
<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:qq="http://www.tencent.com">
 <specVersion>
  <major>1</major>
  <minor>0</minor>
 </specVersion>
 <device>
  <dlna:X_DLNADOC xmlns:dlna="urn:schemas-dlna-org:device-1-0">DMR-1.50</dlna:X_DLNADOC>
  <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
  <friendlyName>H590</friendlyName>
  <manufacturer>Hegel</manufacturer>
  <manufacturerURL>http://www.hegel.com</manufacturerURL>
  <modelDescription>H590</modelDescription>
  <modelName>H590</modelName>
  <modelNumber>1.0</modelNumber>
  <modelURL>http://www.hegel.com</modelURL>
  <serialNumber>0000</serialNumber>
  <UDN>uuid:00000000-0000-0000-0000-000000000000</UDN>
  <presentationURL>http://192.0.2.10</presentationURL>
  <serviceList>
   <service>
    <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
    <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
    <SCPDURL>/RenderingControl.xml</SCPDURL>
    <controlURL>/RenderingControl</controlURL>
    <eventSubURL>/RenderingControl/eventSub</eventSubURL>
   </service>
   <service>
    <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
    <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
    <SCPDURL>/AVTransport.xml</SCPDURL>
    <controlURL>/AVTransport</controlURL>
    <eventSubURL>/AVTransport/eventSub</eventSubURL>
   </service>
   <service>
    <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
    <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>
    <SCPDURL>/ConnectionManager.xml</SCPDURL>
    <controlURL>/ConnectionManager</controlURL>
    <eventSubURL>/ConnectionManager/eventSub</eventSubURL>
   </service>
  </serviceList>
 </device>
 <URLBase>http://192.0.2.10:38400</URLBase>
</root>
"""#

    static let bGetTransportInfo = #"""
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
 <s:Body>
  <u:GetTransportInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
   <CurrentTransportState>PLAYING</CurrentTransportState>
   <CurrentTransportStatus>OK</CurrentTransportStatus>
   <CurrentSpeed>1</CurrentSpeed>
  </u:GetTransportInfoResponse>
 </s:Body>
</s:Envelope>
"""#

    static let bGetMediaInfo = #"""
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
 <s:Body>
  <u:GetMediaInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
   <NrTracks>1</NrTracks>
   <MediaDuration>0:03:38.000</MediaDuration>
   <CurrentURI>http://192.0.2.30/track.flac</CurrentURI>
   <CurrentURIMetaData>&lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot; xmlns:dlna=&quot;urn:schemas-dlna-org:metadata-1-0/&quot;&gt;&lt;item id=&quot;1&quot; parentID=&quot;0&quot; restricted=&quot;1&quot;&gt;&lt;dc:title&gt;Track Title&lt;/dc:title&gt;&lt;dc:creator&gt;Artist Name&lt;/dc:creator&gt;&lt;dc:date&gt;2017-01-01&lt;/dc:date&gt;&lt;upnp:artist&gt;Artist Name&lt;/upnp:artist&gt;&lt;upnp:album&gt;Album Title&lt;/upnp:album&gt;&lt;upnp:genre&gt;Text&lt;/upnp:genre&gt;&lt;upnp:genre&gt;Text&lt;/upnp:genre&gt;&lt;upnp:genre&gt;Text&lt;/upnp:genre&gt;&lt;upnp:albumArtURI dlna:profileID=&quot;JPEG_MED&quot;&gt;http://192.0.2.30/art.jpg&lt;/upnp:albumArtURI&gt;&lt;dc:description&gt;Text&lt;/dc:description&gt;&lt;upnp:icon&gt;Text&lt;/upnp:icon&gt;&lt;upnp:originalTrackNumber&gt;1&lt;/upnp:originalTrackNumber&gt;&lt;res duration=&quot;0:03:38.000&quot; bitrate=&quot;100375&quot; sampleFrequency=&quot;44100&quot; nrAudioChannels=&quot;2&quot; protocolInfo=&quot;http-get:*:audio/flac:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01500000000000000000000000000000&quot;&gt;http://192.0.2.30/track.flac&lt;/res&gt;&lt;upnp:class&gt;object.item.audioItem.musicTrack&lt;/upnp:class&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;</CurrentURIMetaData>
   <NextURI></NextURI>
   <NextURIMetaData></NextURIMetaData>
   <PlayMedium>NETWORK</PlayMedium>
   <RecordMedium>NOT_IMPLEMENTED</RecordMedium>
   <WriteStatus>NOT_IMPLEMENTED</WriteStatus>
  </u:GetMediaInfoResponse>
 </s:Body>
</s:Envelope>
"""#

    static let bGetPositionInfo = #"""
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
 <s:Body>
  <u:GetPositionInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
   <Track>1</Track>
   <TrackDuration>0:03:38.000</TrackDuration>
   <TrackMetaData>&lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot; xmlns:dlna=&quot;urn:schemas-dlna-org:metadata-1-0/&quot;&gt;&lt;item id=&quot;1&quot; parentID=&quot;0&quot; restricted=&quot;1&quot;&gt;&lt;dc:title&gt;Track Title&lt;/dc:title&gt;&lt;dc:creator&gt;Artist Name&lt;/dc:creator&gt;&lt;dc:date&gt;2017-01-01&lt;/dc:date&gt;&lt;upnp:artist&gt;Artist Name&lt;/upnp:artist&gt;&lt;upnp:album&gt;Album Title&lt;/upnp:album&gt;&lt;upnp:genre&gt;Text&lt;/upnp:genre&gt;&lt;upnp:genre&gt;Text&lt;/upnp:genre&gt;&lt;upnp:genre&gt;Text&lt;/upnp:genre&gt;&lt;upnp:albumArtURI dlna:profileID=&quot;JPEG_MED&quot;&gt;http://192.0.2.30/art.jpg&lt;/upnp:albumArtURI&gt;&lt;dc:description&gt;Text&lt;/dc:description&gt;&lt;upnp:icon&gt;Text&lt;/upnp:icon&gt;&lt;upnp:originalTrackNumber&gt;1&lt;/upnp:originalTrackNumber&gt;&lt;res duration=&quot;0:03:38.000&quot; bitrate=&quot;100375&quot; sampleFrequency=&quot;44100&quot; nrAudioChannels=&quot;2&quot; protocolInfo=&quot;http-get:*:audio/flac:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01500000000000000000000000000000&quot;&gt;http://192.0.2.30/track.flac&lt;/res&gt;&lt;upnp:class&gt;object.item.audioItem.musicTrack&lt;/upnp:class&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;</TrackMetaData>
   <TrackURI>http://192.0.2.30/track.flac</TrackURI>
   <RelTime>00:00:34</RelTime>
   <AbsTime>00:00:34</AbsTime>
   <RelCount>34000</RelCount>
   <AbsCount>2147483647</AbsCount>
  </u:GetPositionInfoResponse>
 </s:Body>
</s:Envelope>
"""#

    static let bInfoPlist = #"""
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>model</key>
	<string>H590</string>
	<key>name</key>
	<string>H590</string>
	<key>sourceVersion</key>
	<string>366.0</string>
	<key>statusFlags</key>
	<integer>4</integer>
</dict>
</plist>
"""#

    static let bStatusJSON = #"""
{"airplayHint": "off", "album": "Album Title", "artist": "Artist Name", "durationSeconds": 218, "format": "FLAC \u00b7 44.1 kHz \u00b7 2 ch", "positionSeconds": 34, "state": "PLAYING", "statusFlags": 4, "title": "Track Title", "uriHost": "192.0.2.30"}
"""#

    static let sha256: [String: String] = [
        "aDescription": "0a11fadfb3905cda7f062b578f4fb70e89820595730011f3fc0ffb47796768b1",
        "aGetMediaInfo": "699cbdb1a5d73616c31f10e4749fac8369cc57bf78b0daeb7785cdcf8593a7d9",
        "aGetPositionInfo": "e80a420595c52b5d1d8adf77f2fffc1c05287305b078e3ec1bb4662ebb94015b",
        "aGetTransportInfo": "884e8e50875c8c0161dfdf4e8a3c082518b40b6f9297426528993667ce50c04f",
        "aInfoPlist": "c53846ec40f20afdb0b96ac03e7823269ffcf090f9464d86c0faeb01ef9770f6",
        "aStatusJSON": "fec49e5d2c8be3f00493483246ba9a466e08a02020e2b7b2648fcba1319b7a41",
        "bDescription": "0a11fadfb3905cda7f062b578f4fb70e89820595730011f3fc0ffb47796768b1",
        "bGetMediaInfo": "88b365039fae13a1dfc2545243278e1c95526b0dca4dd7d6c52d7c63e088d400",
        "bGetPositionInfo": "77c6e48b1101f47c487f7653141f77926ea7decfdd60376abd0c57a829742191",
        "bGetTransportInfo": "934f31a1375ac55c3cfedb6f7b11f9ac791043a9d522624d31b15ec0fa11de2f",
        "bInfoPlist": "3c1e70a852c30952e2819bd12a622f06f5d226e2ccb041022f6f12c58b116f0e",
        "bStatusJSON": "76db1e705514bf3be2ff08cc06975cb31cc3880c96cff79e48fa9035b1d83780",
    ]

    static let all: [(name: String, text: String)] = [
        ("aDescription", aDescription), ("aGetTransportInfo", aGetTransportInfo), ("aGetMediaInfo", aGetMediaInfo),
        ("aGetPositionInfo", aGetPositionInfo), ("aInfoPlist", aInfoPlist), ("aStatusJSON", aStatusJSON),
        ("bDescription", bDescription), ("bGetTransportInfo", bGetTransportInfo), ("bGetMediaInfo", bGetMediaInfo),
        ("bGetPositionInfo", bGetPositionInfo), ("bInfoPlist", bInfoPlist), ("bStatusJSON", bStatusJSON),
    ]

    static let descriptionURL = URL(string: "http://192.0.2.10:38400/description.xml")!
    static let infoURL = URL(string: "http://192.0.2.10:7000/info")!
}

/// Serves a capture set as the renderer would: the description on GET, a SOAP body per `SOAPACTION` on POST.
actor CaptureHTTP: HTTPClient {
    private let description: String
    private let bodies: [String: String]
    private let info: String?
    private(set) var requests: [URLRequest] = []

    init(description: String, bodies: [String: String], info: String? = nil) {
        self.description = description
        self.bodies = bodies
        self.info = info
    }

    static func captureA() -> CaptureHTTP {
        CaptureHTTP(description: LiveCapture.aDescription, bodies: [
            "GetTransportInfo": LiveCapture.aGetTransportInfo,
            "GetMediaInfo": LiveCapture.aGetMediaInfo,
            "GetPositionInfo": LiveCapture.aGetPositionInfo,
        ], info: LiveCapture.aInfoPlist)
    }

    static func captureB() -> CaptureHTTP {
        CaptureHTTP(description: LiveCapture.bDescription, bodies: [
            "GetTransportInfo": LiveCapture.bGetTransportInfo,
            "GetMediaInfo": LiveCapture.bGetMediaInfo,
            "GetPositionInfo": LiveCapture.bGetPositionInfo,
        ], info: LiveCapture.bInfoPlist)
    }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = request.url!
        func reply(_ status: Int, _ text: String) -> (Data, HTTPURLResponse) {
            (Data(text.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        if request.httpMethod == "GET", url == LiveCapture.descriptionURL { return reply(200, description) }
        if request.httpMethod == "GET", url == LiveCapture.infoURL, let info { return reply(200, info) }
        if request.httpMethod == "POST", let header = request.value(forHTTPHeaderField: "SOAPACTION"),
           let action = header.split(separator: "#").last.map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }),
           let body = bodies[action] {
            return reply(200, body)
        }
        return reply(404, "")
    }
}

@Suite struct LiveCaptureTests {
    private static func jsonValue(_ key: String, in status: String) throws -> Any? {
        let object = try JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any]
        let value = try #require(object)[key]
        return value is NSNull ? nil : value
    }

    @Test func fixtureBytesMatchTheManifest() {
        for (name, text) in LiveCapture.all {
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(digest == LiveCapture.sha256[name], "\(name)")
        }
        #expect(LiveCapture.sha256.count == LiveCapture.all.count)
    }

    @Test func liveDescriptionParses() async throws {
        let reader = RendererReader(descriptionURL: LiveCapture.descriptionURL, http: CaptureHTTP.captureA())
        let description = try await reader.description()
        #expect(description.deviceType.contains("MediaRenderer"))
        #expect(description.friendlyName == "H590")
        let types = Set(description.services.map(\.serviceType))
        #expect(types.isSuperset(of: [
            "urn:schemas-upnp-org:service:AVTransport:1",
            "urn:schemas-upnp-org:service:RenderingControl:1",
            "urn:schemas-upnp-org:service:ConnectionManager:1",
        ]))
        #expect(description.services.allSatisfy { $0.controlURL.host == "192.0.2.10" && $0.controlURL.port == 38400 })
    }

    @Test func liveDescriptionsMatchTheH590Row() async throws {
        let streamer = try #require(ModelCapabilities.exactMatch("h590")?.streamer)
        let policy = PlayPolicy(behaviour: .unmeasured, streamerInput: streamer.input,
                                rendererModelNames: streamer.rendererModelNames, ceiling: 70, allowUnmeasured: true, latched: false)
        for capture in [CaptureHTTP.captureA(), CaptureHTTP.captureB()] {
            let reader = RendererReader(descriptionURL: LiveCapture.descriptionURL, http: capture)
            let description = try await reader.freshDescription()
            #expect(description.modelName == "H590")
            #expect(description.manufacturer == "Hegel")
            #expect(policy.acceptsRenderer(modelName: description.modelName))
        }
    }

    private func readsThroughCoreHTTPClient(_ capture: CaptureHTTP, status: String) async throws {
        let http: any HTTPClient = capture
        let reader = RendererReader(descriptionURL: LiveCapture.descriptionURL, http: http)
        let transport = try await reader.transportInfo()
        let media = try await reader.mediaInfo()
        let position = try await reader.positionInfo()

        let meta = position.metadata ?? media.metadata
        let uriHost = (position.trackURI ?? media.currentURI).flatMap { URL(string: $0)?.host }
        let duration = position.durationSeconds ?? meta?.resources.first?.durationSeconds
        #expect(try Self.jsonValue("state", in: status) as? String == transport.state.label)
        #expect(try Self.jsonValue("title", in: status) as? String == meta?.title)
        #expect(try Self.jsonValue("artist", in: status) as? String == meta?.artist)
        #expect(try Self.jsonValue("album", in: status) as? String == meta?.album)
        #expect(try Self.jsonValue("format", in: status) as? String == meta?.resources.first.map(FormatLine.make))
        #expect(try Self.jsonValue("positionSeconds", in: status) as? Double == position.relTimeSeconds)
        #expect(try Self.jsonValue("durationSeconds", in: status) as? Double == duration)
        #expect(try Self.jsonValue("uriHost", in: status) as? String == uriHost)

        let requests = await capture.requests
        #expect(requests.filter { $0.httpMethod == "GET" }.count == 1)
        let posts = requests.filter { $0.httpMethod == "POST" }
        #expect(posts.count == 3)
        #expect(posts.allSatisfy { $0.url?.host == "192.0.2.10" && $0.url?.port == 38400 })
    }

    @Test func liveReadsThroughCoreHTTPClient() async throws {
        try await readsThroughCoreHTTPClient(CaptureHTTP.captureA(), status: LiveCapture.aStatusJSON)
        try await readsThroughCoreHTTPClient(CaptureHTTP.captureB(), status: LiveCapture.bStatusJSON)
    }

    @Test func captureBFillsTheCard() async throws {
        let status = LiveCapture.bStatusJSON
        let driver = StreamerDriver(descriptionURL: LiveCapture.descriptionURL, airPlayInfoURL: LiveCapture.infoURL,
                                    http: CaptureHTTP.captureB())
        let state = try #require(try await driver.poll())
        let uriHost = try Self.jsonValue("uriHost", in: status) as? String
        #expect(state.origin == .upnp(owner: .foreign(host: uriHost)))
        let name = try #require(try Self.jsonValue("state", in: status) as? String)
        #expect(state.phase == (name == "PLAYING" ? .playing : .paused))
        #expect(state.title == (try Self.jsonValue("title", in: status) as? String))
        #expect(state.artist == (try Self.jsonValue("artist", in: status) as? String))
        #expect(state.album == (try Self.jsonValue("album", in: status) as? String))
        #expect(state.formatLine == (try Self.jsonValue("format", in: status) as? String))
        #expect(state.positionSeconds == (try Self.jsonValue("positionSeconds", in: status) as? Double))
        #expect(state.durationSeconds == (try Self.jsonValue("durationSeconds", in: status) as? Double))
        #expect(state.commands == [])
        #expect(NowPlayingLines(state)?.chip == nil)
    }

    @Test func liveAirPlayInfoParses() throws {
        let info = try #require(AirPlayInfo.parse(plist: Data(LiveCapture.aInfoPlist.utf8)))
        #expect(info.name == "H590")
        #expect(try Self.jsonValue("statusFlags", in: LiveCapture.aStatusJSON) as? Int == info.statusFlags)
        #expect(try (Self.jsonValue("airplayHint", in: LiveCapture.aStatusJSON) as? String == "on") == info.sessionHint)
    }
}
