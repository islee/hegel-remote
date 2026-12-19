// FakeRenderer.swift: a loopback UPnP MediaRenderer standing in for the H590's streamer, for tests and `fakeamp --renderer`.
//
// Purpose: answers the description, the AVTransport / RenderingControl / ConnectionManager actions the app will use, and
//   the AirPlay `/info` plist, and moves `FakeAmp`'s volume the way the H590 might (five volume modes, because the real
//   behaviour is unmeasured: at the Play request, on reaching PLAYING, at SetVolume, or when the amp selects the streamer
//   input, from a packet or the front panel; at once or `moveLag` later), all logged to the shared `EventLog` so tests assert on cross-device order.
// Context: development only; Apple-only. Never imports HegelStreamer: requests are read with a private XML parser and
//   replies come from the literal templates below, so a test that reads the fake through `RendererReader` checks two
//   independent codecs. `/info` is served on this renderer's own port, never 7000 (on a Mac, 7000 is the Mac's own
//   AirPlay receiver). The description's `modelName` is an option, changeable at run time. Control paths are deliberately not `/AVTransport...`. State sits under `lock`; the lock is never
//   held across a call into FakeAmp or the `onAction` hook.
// Strict mode: `Options.declaredWrites` non-nil makes the fake a test-side tripwire. It still answers every request as
//   usual, and `undeclared` collects each received write action (any action but Get* and Browse) outside the set and
//   each fault 401 it returned, so a test that declared no writes fails on the first write or malformed request.
//   `FakeMediaServer` reuses the XML reader and templates.
// Dependencies: Foundation, FakeHTTPListener, EventLog, FakeAmp.
import Foundation

public final class FakeRenderer: @unchecked Sendable {
    public enum VolumeMode: String, Sendable, CaseIterable { case inert, followsAtPlay, followsAtPlaying, followsAtSet, followsAtInputSelect }

    public struct Options: Sendable {
        public var volumeMode: VolumeMode = .inert
        public var volumeOffset = 0
        public var streamerInput = 12
        public var initialVolume = 20
        public var startsOnSetURI = false
        public var playingDelay: TimeInterval = 0
        /// How long after its trigger a follow mode moves the amp (0: at once on the trigger; for a request trigger,
        /// before its reply).
        public var moveLag: TimeInterval = 0
        public var clearsURIAtEnd = false
        public var trackDuration: TimeInterval = 180
        public var failing: Set<String> = []
        public var airPlayFlags = 0x4
        public var realtimeClock = false
        /// The description's `modelName`; nil omits the element.
        public var modelName: String? = "H590"
        /// nil: not strict. A set: strict, and `undeclared` records every write action outside it and every fault 401.
        public var declaredWrites: Set<String>? = nil
        public init() {}
    }

    public struct Argument: Equatable, Sendable {
        public let name: String
        public let value: String
    }

    public struct Request: Equatable, Sendable {
        public let action: String
        public let arguments: [Argument]
    }

    public let events: EventLog
    private let options: Options
    private let amp: FakeAmp?
    private let lock = NSLock()
    private var listener: FakeHTTPListener!
    private var transport = "NO_MEDIA_PRESENT"
    private var volume: Int
    private var uri = ""
    private var metadata = ""
    private var position: Double = 0
    private var flags: Int
    private var modelName: String?
    private var descriptionGets = 0
    private var hook: (@Sendable (Request) -> Void)?
    private var clock: Task<Void, Never>?
    private var playGeneration = 0
    private var stopped = false
    private var undeclaredLog: [String] = []

    private init(amp: FakeAmp?, events: EventLog, options: Options) {
        self.amp = amp
        self.events = events
        self.options = options
        volume = options.initialVolume
        flags = options.airPlayFlags
        modelName = options.modelName
    }

    public static func start(port: UInt16 = 0, amp: FakeAmp? = nil, events: EventLog? = nil,
                             options: Options = .init()) async throws -> FakeRenderer {
        let renderer = FakeRenderer(amp: amp, events: events ?? amp?.events ?? EventLog(), options: options)
        renderer.listener = try await FakeHTTPListener.start(port: port) { [weak renderer] request in
            renderer?.handle(request) ?? FakeHTTPListener.Response(status: 500)
        }
        if let amp, options.volumeMode == .followsAtInputSelect {
            amp.setPacketObserver { [weak renderer] packet in
                if packet == "-i.\(options.streamerInput)" { renderer?.followMove() }
            }
        }
        if options.realtimeClock {
            renderer.clock = Task { [weak renderer] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    renderer?.advance(seconds: 1)
                }
            }
        }
        return renderer
    }

    public var port: UInt16 { listener.port }
    public var descriptionURL: URL { URL(string: "\(listener.baseURL)/description.xml")! }
    public var airPlayInfoURL: URL { URL(string: "\(listener.baseURL)/info")! }

    public func setOnAction(_ hook: (@Sendable (Request) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        self.hook = hook
    }

    public var transportState: String { locked { transport } }
    public var upnpVolume: Int { locked { volume } }
    public var currentURI: String { locked { uri } }
    public var positionSeconds: Double { locked { position } }

    /// Strict mode only (`Options.declaredWrites`): "<action>" for each undeclared write received, "fault 401 <action>"
    /// for each fault 401 returned, in arrival order. Always empty when not strict.
    public var undeclared: [String] { locked { undeclaredLog } }

    public func setAirPlayFlags(_ value: Int) { locked { flags = value } }

    public func setModelName(_ name: String?) { locked { modelName = name } }

    /// How many description GETs were served (not logged to the `EventLog`).
    public var descriptionFetches: Int { locked { descriptionGets } }

    public func stop() {
        clock?.cancel()
        locked { playGeneration += 1; stopped = true }
        amp?.setPacketObserver(nil)
        listener.stop()
    }

    /// Adds `seconds` to the position while PLAYING; reaching `trackDuration` finishes the track.
    public func advance(seconds: Double) {
        locked {
            guard transport == "PLAYING" else { return }
            position += seconds
            if position >= options.trackDuration { finishLocked() }
        }
    }

    public func finishTrack() { locked { finishLocked() } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func finishLocked() {
        position = 0
        if options.clearsURIAtEnd {
            uri = ""
            metadata = ""
            setState("NO_MEDIA_PRESENT")
        } else {
            setState("STOPPED")
        }
    }

    private func setState(_ state: String) {
        transport = state
        events.append(.renderer, .changed, "state \(state)")
    }

    /// A follow mode's move: now, or `moveLag` later. A lagged move is dropped only by `stop()`; a renderer Stop does
    /// not cancel it (the adversarial reading of an unmeasured module); a move already past its check when `stop()`
    /// lands still happens. Callers do not hold `lock`.
    private func followMove() {
        guard options.moveLag > 0 else { return moveAmp() }
        DispatchQueue.global().asyncAfter(deadline: .now() + options.moveLag) { [weak self] in
            guard let self, !locked({ stopped }) else { return }
            moveAmp()
        }
    }

    /// Moves the amp to the UPnP volume (plus offset) as it is now, not as it was at the trigger. Not atomic with the
    /// trigger: a Stop that lands after a delayed PLAYING and before this call still sees the amp move.
    private func moveAmp() {
        guard let amp else { return }
        amp.streamerSetVolume(min(100, max(0, upnpVolume + options.volumeOffset)))
    }

    // MARK: Routing

    private static let services: [String: String] = [
        "/ctl/r-avt": "AVTransport", "/ctl/r-rc": "RenderingControl", "/ctl/r-cm": "ConnectionManager",
    ]

    private func handle(_ request: FakeHTTPListener.Request) -> FakeHTTPListener.Response {
        let path = String(request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        if request.method == "GET", path == "/description.xml" {
            let name = locked { descriptionGets += 1; return modelName }
            return .init(status: 200, body: Data(Self.descriptionXML(modelName: name).utf8))
        }
        if request.method == "GET", path == "/info" {
            let info: [String: Any] = ["model": "H590", "name": "FAKEAMP", "statusFlags": locked { flags }]
            let plist = (try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)) ?? Data()
            return .init(status: 200, contentType: "application/x-apple-binary-plist", body: plist)
        }
        if request.method == "POST", let kind = Self.services[path] { return soap(request, kind: kind) }
        events.append(.renderer, .sent, "http 404 \(request.method) \(request.path)")
        return .init(status: 404)
    }

    private func soap(_ request: FakeHTTPListener.Request, kind: String) -> FakeHTTPListener.Response {
        let header = (request.headers["soapaction"] ?? "").replacingOccurrences(of: "\"", with: "")
        let parts = header.split(separator: "#", maxSplits: 1).map(String.init)
        let serviceType = "urn:schemas-upnp-org:service:\(kind):1"
        guard parts.count == 2, parts[0].hasPrefix("urn:schemas-upnp-org:service:\(kind):"), !parts[1].isEmpty,
              let arguments = ArgumentReader.read(request.body, action: parts[1]) else {
            return fault(401, action: parts.last ?? "-")
        }
        let action = parts[1]
        events.append(.renderer, .received, ([action] + arguments.map { "\($0.name)=\($0.value)" }).joined(separator: " "))
        recordIfUndeclaredWrite(action)
        let call = Request(action: action, arguments: arguments)
        let onAction = locked { hook }
        onAction?(call)
        if options.failing.contains(action) { return fault(501, action: action) }
        var ampMove = false
        let outcome: Outcome = locked { apply(call, kind: kind, ampMove: &ampMove) }
        // CRITICAL: never hold the lock while calling FakeAmp or the onAction hook (both may call back in).
        if ampMove { followMove() }
        switch outcome {
        case .fault(let code): return fault(code, action: action)
        case .reply(let values):
            events.append(.renderer, .sent, (["\(action)Response"] + values.map { "\($0.0)=\($0.1)" }).joined(separator: " "))
            let args = values.map { "<\($0.0)>\(Self.xmlEscape($0.1))</\($0.0)>" }.joined()
            let xml = Self.responseTemplate.replacingOccurrences(of: "{ACTION}", with: action)
                .replacingOccurrences(of: "{SERVICE}", with: serviceType)
                .replacingOccurrences(of: "{ARGS}", with: args)
            return .init(status: 200, body: Data(xml.utf8))
        }
    }

    private func recordIfUndeclaredWrite(_ action: String) {
        guard let declared = options.declaredWrites, !action.hasPrefix("Get"), action != "Browse",
              !declared.contains(action) else { return }
        locked { undeclaredLog.append(action) }
    }

    private func fault(_ code: Int, action: String) -> FakeHTTPListener.Response {
        if options.declaredWrites != nil, code == 401 { locked { undeclaredLog.append("fault 401 \(action)") } }
        events.append(.renderer, .sent, "\(action) fault \(code)")
        let description = [401: "Invalid Action", 402: "Invalid Args", 501: "Action Failed", 701: "Transition not available"][code] ?? "Error"
        let xml = Self.faultTemplate.replacingOccurrences(of: "{CODE}", with: String(code))
            .replacingOccurrences(of: "{DESCRIPTION}", with: Self.xmlEscape(description))
        return .init(status: 500, body: Data(xml.utf8))
    }


    // MARK: Actions

    private enum Outcome { case reply([(String, String)]), fault(Int) }

    private func apply(_ call: Request, kind: String, ampMove: inout Bool) -> Outcome {
        func arg(_ name: String) -> String { call.arguments.first { $0.name == name }?.value ?? "" }
        let hasURI = !uri.isEmpty
        if let required = Self.requiredArguments[call.action],
           !required.allSatisfy({ name in call.arguments.contains { $0.name == name } }) {
            return .fault(402)
        }
        switch (kind, call.action) {
        case ("AVTransport", "SetAVTransportURI"):
            uri = arg("CurrentURI")
            metadata = arg("CurrentURIMetaData")
            position = 0
            events.append(.renderer, .changed, "uri \(uri)")
            if options.startsOnSetURI {
                startPlaying(ampMove: &ampMove)
            } else {
                setState("STOPPED")
            }
            return .reply([])
        case ("AVTransport", "Play"):
            guard hasURI else { return .fault(701) }
            startPlaying(ampMove: &ampMove)
            return .reply([])
        case ("AVTransport", "Pause"):
            guard transport == "PLAYING" else { return .fault(701) }
            setState("PAUSED_PLAYBACK")
            return .reply([])
        case ("AVTransport", "Stop"):
            guard hasURI else { return .fault(701) }
            position = 0
            setState("STOPPED")
            return .reply([])
        case ("AVTransport", "GetTransportInfo"):
            return .reply([("CurrentTransportState", transport), ("CurrentTransportStatus", "OK"), ("CurrentSpeed", "1")])
        case ("AVTransport", "GetMediaInfo"):
            return .reply([
                ("NrTracks", hasURI ? "1" : "0"), ("MediaDuration", hasURI ? Self.hms(options.trackDuration) : "0:00:00"),
                ("CurrentURI", uri), ("CurrentURIMetaData", metadata), ("NextURI", ""), ("NextURIMetaData", ""),
                ("PlayMedium", "NETWORK"), ("RecordMedium", "NOT_IMPLEMENTED"), ("WriteStatus", "NOT_IMPLEMENTED"),
            ])
        case ("AVTransport", "GetPositionInfo"):
            return .reply([
                ("Track", hasURI ? "1" : "0"), ("TrackDuration", hasURI ? Self.hms(options.trackDuration) : "0:00:00"),
                ("TrackMetaData", metadata), ("TrackURI", uri), ("RelTime", Self.hms(position)),
                ("AbsTime", "NOT_IMPLEMENTED"), ("RelCount", "2147483647"), ("AbsCount", "2147483647"),
            ])
        case ("AVTransport", "GetCurrentTransportActions"):
            let actions = ["PLAYING": "Pause,Stop", "TRANSITIONING": "Stop", "PAUSED_PLAYBACK": "Play,Stop", "STOPPED": "Play"][transport] ?? ""
            return .reply([("Actions", actions)])
        case ("RenderingControl", "GetVolume"):
            return .reply([("CurrentVolume", String(volume))])
        case ("RenderingControl", "SetVolume"):
            guard let n = Int(arg("DesiredVolume")), (0...100).contains(n) else { return .fault(402) }
            volume = n
            events.append(.renderer, .changed, "volume \(n)")
            if options.volumeMode == .followsAtSet { ampMove = true }
            return .reply([])
        case ("RenderingControl", "GetMute"):
            return .reply([("CurrentMute", "0")])
        case ("ConnectionManager", "GetProtocolInfo"):
            return .reply([("Source", ""), ("Sink", Self.sink)])
        default:
            return .fault(401)
        }
    }

    /// The start of playback, from Play or from SetAVTransportURI on a `startsOnSetURI` renderer: PLAYING now, or
    /// TRANSITIONING then PLAYING after `playingDelay` unless a later Play, a Stop or `stop()` intervened (generation
    /// check). `followsAtPlay` moves at the request, `followsAtPlaying` on reaching PLAYING. Called with `lock` held.
    private func startPlaying(ampMove: inout Bool) {
        if options.volumeMode == .followsAtPlay { ampMove = true }
        guard options.playingDelay > 0 else {
            setState("PLAYING")
            if options.volumeMode == .followsAtPlaying { ampMove = true }
            return
        }
        setState("TRANSITIONING")
        playGeneration += 1
        let generation = playGeneration
        DispatchQueue.global().asyncAfter(deadline: .now() + options.playingDelay) { [weak self] in
            guard let self else { return }
            let reached = locked {
                guard transport == "TRANSITIONING", playGeneration == generation else { return false }
                setState("PLAYING")
                return true
            }
            // CRITICAL: the amp moves after the lock is released (moveAmp calls into FakeAmp).
            if reached, options.volumeMode == .followsAtPlaying { followMove() }
        }
    }

    /// Arguments each served action must carry, by name (a real renderer answers 402 when one is missing). An action
    /// absent here either takes none or is not served (it answers 401).
    private static let requiredArguments: [String: [String]] = [
        "SetAVTransportURI": ["InstanceID", "CurrentURI", "CurrentURIMetaData"],
        "Play": ["InstanceID", "Speed"],
        "Pause": ["InstanceID"],
        "Stop": ["InstanceID"],
        "GetTransportInfo": ["InstanceID"],
        "GetMediaInfo": ["InstanceID"],
        "GetPositionInfo": ["InstanceID"],
        "GetCurrentTransportActions": ["InstanceID"],
        "GetVolume": ["InstanceID", "Channel"],
        "SetVolume": ["InstanceID", "Channel", "DesiredVolume"],
        "GetMute": ["InstanceID", "Channel"],
    ]

    private static func hms(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }


    // MARK: Templates

    static func xmlEscape(_ s: String) -> String {
        var out = ""
        for c in s {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(c)
            }
        }
        return out
    }

    static let responseTemplate = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
        + "<s:Body><u:{ACTION}Response xmlns:u=\"{SERVICE}\">{ARGS}</u:{ACTION}Response></s:Body></s:Envelope>"

    static let faultTemplate = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
        + "<s:Body><s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>"
        + "<UPnPError xmlns=\"urn:schemas-upnp-org:control-1-0\"><errorCode>{CODE}</errorCode>"
        + "<errorDescription>{DESCRIPTION}</errorDescription></UPnPError></detail></s:Fault></s:Body></s:Envelope>"

    private static func descriptionXML(modelName: String?) -> String {
        "<?xml version=\"1.0\"?>"
        + "<root xmlns=\"urn:schemas-upnp-org:device-1-0\"><specVersion><major>1</major><minor>0</minor></specVersion>"
        + "<device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>"
        + "<friendlyName>FAKEAMP H590</friendlyName><manufacturer>Fake</manufacturer>"
        + (modelName.map { "<modelName>\(xmlEscape($0))</modelName>" } ?? "")
        + "<serviceList>"
        + "<service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>"
        + "<serviceId>urn:upnp-org:serviceId:AVTransport</serviceId><controlURL>/ctl/r-avt</controlURL><eventSubURL>/evt/r-avt</eventSubURL></service>"
        + "<service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>"
        + "<serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId><controlURL>/ctl/r-rc</controlURL><eventSubURL>/evt/r-rc</eventSubURL></service>"
        + "<service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>"
        + "<serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId><controlURL>/ctl/r-cm</controlURL><eventSubURL>/evt/r-cm</eventSubURL></service>"
        + "</serviceList></device></root>"
    }

    private static let sink = "http-get:*:audio/flac:*,http-get:*:audio/x-flac:*,http-get:*:audio/wav:*,http-get:*:audio/x-wav:*,"
        + "http-get:*:audio/L16;rate=44100;channels=2:*,http-get:*:audio/L16;rate=44100;channels=1:*,"
        + "http-get:*:audio/L16;rate=48000;channels=2:*,http-get:*:audio/L16;rate=48000;channels=1:*,"
        + "http-get:*:audio/mpeg:*,http-get:*:audio/mp4:*,http-get:*:audio/vnd.dlna.adts:*,http-get:*:audio/3gpp:*,"
        + "http-get:*:audio/x-ms-wma:*,http-get:*:application/ogg:*"

}

/// The children of the action element, in order, by local name; nil when the body has no such element or is not XML.
final class ArgumentReader: NSObject, XMLParserDelegate {
    private let action: String
    private var depth = 0
    private var actionDepth: Int?
    private var current: (name: String, text: String)?
    private var found: [FakeRenderer.Argument] = []

    private init(action: String) { self.action = action }

    static func read(_ body: Data, action: String) -> [FakeRenderer.Argument]? {
        let reader = ArgumentReader(action: action)
        let parser = XMLParser(data: body)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.actionDepth != nil else { return nil }
        return reader.found
    }

    private static func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init) ?? name }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        depth += 1
        let name = Self.local(elementName)
        if actionDepth == nil, name == action { actionDepth = depth } else if depth == (actionDepth ?? -1) + 1 { current = (name, "") }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { current?.text += string }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { current?.text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if depth == (actionDepth ?? -1) + 1, let c = current {
            found.append(.init(name: c.name, value: c.text))
            current = nil
        }
        depth -= 1
    }
}
