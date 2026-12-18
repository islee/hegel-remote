// FakeMediaServer.swift: a loopback UPnP MediaServer (ContentDirectory `Browse` only) with a synthetic tree, for tests
//   and `fakeamp --media-server`.
//
// Purpose: serves a description and answers `BrowseDirectChildren` over a fixed tree: Music > Albums > two albums, and a
//   250-track container (`bigContainerID`) for paging tests. `res` elements are Plex-shaped (P22): duration, bitrate in
//   bytes per second, sampleFrequency, nrAudioChannels, no bitsPerSample; one track carries two `res` (a transcode, then
//   the original). `maxReturned` makes the server return fewer objects than requested, as real servers do.
// Context: development only; Apple-only (via FakeHTTPListener). Never imports HegelStreamer: requests are read with
//   `ArgumentReader` and replies come from literal templates, so a test that reads the fake through `MediaServerReader`
//   checks two independent codecs. Every fixture is synthetic (127.0.0.1, "Fixture ..." titles). State sits under
//   `lock`; the lock is never held across a listener call.
// Tripwire: `undeclared` lists every request that is neither a GET of the description nor a ContentDirectory `Browse`
//   POST (a 404, another action, a malformed SOAPACTION), so a test that expects a read-only client asserts it is empty.
//   `BrowseMetadata` is answered with fault 720 and is not recorded as undeclared; nothing is meant to call it.
// Dependencies: Foundation, FakeHTTPListener, FakeRenderer (XML reader and templates).
import Foundation

public final class FakeMediaServer: @unchecked Sendable {
    public struct Options: Sendable {
        /// Most objects one Browse returns, below RequestedCount (servers may return fewer); nil = as requested.
        public var maxReturned: Int? = nil
        public var friendlyName = "Fixture Media Server"
        public init() {}
    }

    public struct BrowseCall: Equatable, Sendable {
        public let objectID, flag: String
        public let start, count: Int
    }

    public static let descriptionPath = "/DeviceDescription.xml"
    public static let bigContainerID = "c-big"

    private static let cdsPath = "/ctl/s-cds"
    private static let cmPath = "/ctl/s-cm"
    private static let cdsType = "urn:schemas-upnp-org:service:ContentDirectory:1"

    private let listener: FakeHTTPListener
    private let options: Options
    private let lock = NSLock()
    private var calls: [BrowseCall] = []
    private var undeclaredLog: [String] = []

    private init(listener: FakeHTTPListener, options: Options) {
        self.listener = listener
        self.options = options
    }

    public static func start(port: UInt16 = 0, options: Options = .init()) async throws -> FakeMediaServer {
        let listener = try await FakeHTTPListener.start(port: port) { _ in .init(status: 404) }
        let server = FakeMediaServer(listener: listener, options: options)
        listener.setResponder { [unowned server] request in server.handle(request) }
        return server
    }

    public var port: UInt16 { listener.port }
    public var descriptionURL: URL { URL(string: "http://127.0.0.1:\(port)\(Self.descriptionPath)")! }
    public var browseCalls: [BrowseCall] { locked { calls } }
    public var requestCount: Int { listener.received.count }

    /// "<METHOD> <path>" (plus " <action>" for a POST) for every request that is neither a GET of the description
    /// nor a ContentDirectory Browse POST, in arrival order. Tests assert it is empty.
    public var undeclared: [String] { locked { undeclaredLog } }

    public func stop() { listener.stop() }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func handle(_ request: FakeHTTPListener.Request) -> FakeHTTPListener.Response {
        if request.method == "GET", request.path == Self.descriptionPath {
            return .init(status: 200, body: Data(descriptionXML.utf8))
        }
        let isControl = request.method == "POST" && (request.path == Self.cdsPath || request.path == Self.cmPath)
        guard isControl else {
            locked { undeclaredLog.append("\(request.method) \(request.path)") }
            return .init(status: 404)
        }
        let header = (request.headers["soapaction"] ?? "").replacingOccurrences(of: "\"", with: "")
        let parts = header.split(separator: "#", maxSplits: 1).map(String.init)
        guard request.path == Self.cdsPath, parts.count == 2, parts[0] == Self.cdsType, parts[1] == "Browse" else {
            locked { undeclaredLog.append("POST \(request.path) \(parts.last ?? "-")") }
            return fault(401, description: "Invalid Action")
        }
        return browse(request.body)
    }

    private func browse(_ body: Data) -> FakeHTTPListener.Response {
        guard let arguments = ArgumentReader.read(body, action: "Browse") else { return fault(402, description: "Invalid Args") }
        func value(_ name: String) -> String? { arguments.first { $0.name == name }?.value }
        guard let objectID = value("ObjectID"), let flag = value("BrowseFlag"),
              let start = value("StartingIndex").flatMap({ Int($0) }), start >= 0,
              let count = value("RequestedCount").flatMap({ Int($0) }), count >= 0 else {
            return fault(402, description: "Invalid Args")
        }
        locked { calls.append(BrowseCall(objectID: objectID, flag: flag, start: start, count: count)) }
        guard flag == "BrowseDirectChildren" else { return fault(720, description: "Cannot process the request") }
        let children = Self.tree[objectID] ?? []
        let limit = min(count, options.maxReturned ?? count)
        let slice = start < children.count ? Array(children[start..<min(children.count, start + limit)]) : []
        let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" "
            + "xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">"
            + slice.map { didl($0, parentID: objectID) }.joined() + "</DIDL-Lite>"
        let fields = [("Result", didl), ("NumberReturned", String(slice.count)), ("TotalMatches", String(children.count)),
                      ("UpdateID", "1")]
        let args = fields.map { "<\($0.0)>\(FakeRenderer.xmlEscape($0.1))</\($0.0)>" }.joined()
        let xml = FakeRenderer.responseTemplate.replacingOccurrences(of: "{ACTION}", with: "Browse")
            .replacingOccurrences(of: "{SERVICE}", with: Self.cdsType)
            .replacingOccurrences(of: "{ARGS}", with: args)
        return .init(status: 200, body: Data(xml.utf8))
    }

    private func fault(_ code: Int, description: String) -> FakeHTTPListener.Response {
        let xml = FakeRenderer.faultTemplate.replacingOccurrences(of: "{CODE}", with: String(code))
            .replacingOccurrences(of: "{DESCRIPTION}", with: FakeRenderer.xmlEscape(description))
        return .init(status: 500, body: Data(xml.utf8))
    }

    private var descriptionXML: String {
        "<?xml version=\"1.0\"?>"
            + "<root xmlns=\"urn:schemas-upnp-org:device-1-0\"><specVersion><major>1</major><minor>0</minor></specVersion>"
            + "<device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>"
            + "<friendlyName>\(FakeRenderer.xmlEscape(options.friendlyName))</friendlyName>"
            + "<manufacturer>Fake</manufacturer><modelName>Fixture</modelName><serviceList>"
            + "<service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>"
            + "<serviceId>urn:upnp-org:serviceId:ContentDirectory</serviceId><controlURL>\(Self.cdsPath)</controlURL>"
            + "<eventSubURL>/evt/s-cds</eventSubURL></service>"
            + "<service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>"
            + "<serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId><controlURL>\(Self.cmPath)</controlURL>"
            + "<eventSubURL>/evt/s-cm</eventSubURL></service>"
            + "</serviceList></device></root>"
    }

    // MARK: Tree

    private struct Res {
        let mime: String
        let protocolInfo: String
        let ext: String
        var bitrate: Int?
        var sampleFrequency: Int? = 44100
    }

    private enum Node {
        case container(id: String, title: String, childCount: Int)
        case track(id: String, title: String, album: String, number: Int, isVideo: Bool, res: [Res])
    }

    private static let flac = Res(mime: "audio/flac", protocolInfo: "http-get:*:audio/flac:DLNA.ORG_OP=01;DLNA.ORG_CI=0",
                                  ext: "flac", bitrate: 110250)
    private static let mp3 = Res(mime: "audio/mpeg", protocolInfo: "http-get:*:audio/mpeg:DLNA.ORG_OP=01", ext: "mp3",
                                 bitrate: 40000)
    private static let mp3Transcode = Res(mime: "audio/mpeg", protocolInfo: "http-get:*:audio/mpeg:DLNA.ORG_OP=01;DLNA.ORG_CI=1",
                                          ext: "mp3", bitrate: 40000)
    private static let dsf = Res(mime: "audio/x-dsf", protocolInfo: "http-get:*:audio/x-dsf:*", ext: "dsf", bitrate: nil)
    private static let l16 = Res(mime: "audio/L16", protocolInfo: "http-get:*:audio/L16;rate=96000;channels=2:*", ext: "wav",
                                 bitrate: 384000, sampleFrequency: 96000)
    private static let clip = Res(mime: "video/mp4", protocolInfo: "http-get:*:video/mp4:*", ext: "mp4", bitrate: nil)

    private static let tree: [String: [Node]] = {
        var tree: [String: [Node]] = [
            "0": [.container(id: "c-music", title: "Music", childCount: 2)],
            "c-music": [.container(id: "c-albums", title: "Albums", childCount: 2),
                        .container(id: bigContainerID, title: "Many Tracks", childCount: 250)],
            "c-albums": [.container(id: "a-1", title: "Fixture Album One", childCount: 3),
                         .container(id: "a-2", title: "Fixture Album Two", childCount: 3)],
            "a-1": [.track(id: "t-1-1", title: "Fixture Track One", album: "Fixture Album One", number: 1, isVideo: false,
                           res: [mp3Transcode, flac]),
                    .track(id: "t-1-2", title: "Fixture Track Two", album: "Fixture Album One", number: 2, isVideo: false, res: [flac]),
                    .track(id: "t-1-3", title: "Fixture Track Three", album: "Fixture Album One", number: 3, isVideo: false, res: [dsf])],
            "a-2": [.track(id: "t-2-1", title: "Fixture Track Four", album: "Fixture Album Two", number: 1, isVideo: false, res: [mp3]),
                    .track(id: "t-2-2", title: "Fixture Track Five", album: "Fixture Album Two", number: 2, isVideo: false, res: [l16]),
                    .track(id: "t-2-3", title: "Fixture Clip", album: "Fixture Album Two", number: 3, isVideo: true, res: [clip])],
        ]
        tree[bigContainerID] = (1...250).map { n in
            let label = String(format: "%03d", n)
            return .track(id: "big-\(label)", title: "Fixture Track \(label)", album: "Many Tracks", number: n, isVideo: false, res: [flac])
        }
        return tree
    }()

    private func didl(_ node: Node, parentID: String) -> String {
        let esc = FakeRenderer.xmlEscape
        switch node {
        case .container(let id, let title, let childCount):
            return "<container id=\"\(esc(id))\" parentID=\"\(esc(parentID))\" childCount=\"\(childCount)\" restricted=\"1\">"
                + "<dc:title>\(esc(title))</dc:title><upnp:class>object.container</upnp:class></container>"
        case .track(let id, let title, let album, let number, let isVideo, let res):
            let cls = isVideo ? "object.item.videoItem" : "object.item.audioItem.musicTrack"
            let resources = res.map { r -> String in
                var attributes = "duration=\"0:03:10.000\""
                if let bitrate = r.bitrate { attributes += " bitrate=\"\(bitrate)\"" }
                if let rate = r.sampleFrequency { attributes += " sampleFrequency=\"\(rate)\"" }
                attributes += " nrAudioChannels=\"2\""
                return "<res \(attributes) protocolInfo=\"\(esc(r.protocolInfo))\">http://127.0.0.1:\(port)/media/\(id).\(r.ext)</res>"
            }.joined()
            return "<item id=\"\(esc(id))\" parentID=\"\(esc(parentID))\" restricted=\"1\">"
                + "<dc:title>\(esc(title))</dc:title><upnp:class>\(cls)</upnp:class>"
                + "<upnp:artist>Fixture Artist</upnp:artist><upnp:album>\(esc(album))</upnp:album>"
                + "<upnp:originalTrackNumber>\(number)</upnp:originalTrackNumber>\(resources)</item>"
        }
    }
}
