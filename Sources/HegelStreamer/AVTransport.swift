// AVTransport.swift: read-only UPnP renderer client (transport, position, volume, protocol info).
//
// Purpose: `RendererReader` reads what a UPnP renderer reports it is playing; it can send no write.
// Context: every call goes through `SOAPClient` and the closed `ReadAction` set. The device description is fetched once
//   and cached; `freshDescription()` re-fetches and replaces it. `trace` receives each response body (the description first, under the name "description"), so a CLI
//   can show raw bodies without the reader exposing its HTTP. Bodies can carry titles and tokenised stream URLs.
// Dependencies: Foundation, StreamerHTTP.swift, DeviceDescription.swift, DIDLLite.swift.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum TransportState: Sendable, Equatable {
    case playing, paused, stopped, transitioning, noMedia
    case other(String)

    init(_ raw: String) {
        switch raw {
        case "PLAYING": self = .playing
        case "PAUSED_PLAYBACK": self = .paused
        case "STOPPED": self = .stopped
        case "TRANSITIONING": self = .transitioning
        case "NO_MEDIA_PRESENT": self = .noMedia
        default: self = .other(raw)
        }
    }

    public var label: String {
        switch self {
        case .playing: "PLAYING"
        case .paused: "PAUSED_PLAYBACK"
        case .stopped: "STOPPED"
        case .transitioning: "TRANSITIONING"
        case .noMedia: "NO_MEDIA_PRESENT"
        case .other(let raw): raw
        }
    }
}

public enum HMS {
    /// `H+:MM:SS(.fff)?` to seconds; empty, NOT_IMPLEMENTED, more than 100000 hours or anything else is nil.
    public static func parse(_ s: String) -> Double? {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let h = Int(parts[0]), let m = Int(parts[1]), (0..<60).contains(m),
              let sec = Double(parts[2]), sec >= 0, sec < 60, !parts[2].hasPrefix("+"), !parts[2].hasPrefix("-"),
              h >= 0, h <= 100_000 else { return nil }
        let total = Double(h) * 3600 + Double(m * 60) + sec
        return total.isFinite ? total : nil
    }
}

private func known(_ s: String?) -> String? {
    guard let s, !s.isEmpty, s != "NOT_IMPLEMENTED" else { return nil }
    return s
}

private func metadata(_ s: String?) -> DIDLObject? { known(s).flatMap { DIDLLite.parse($0).first } }

public struct TransportInfo: Sendable, Equatable {
    public let state: TransportState
    public let status: String

    init(fields: [String: String]) {
        state = TransportState(fields["CurrentTransportState"] ?? "")
        status = fields["CurrentTransportStatus"] ?? ""
    }
}

public struct MediaInfo: Sendable, Equatable {
    public let nrTracks: Int
    public let currentURI: String?
    public let metadata: DIDLObject?

    init(fields: [String: String]) {
        nrTracks = fields["NrTracks"].flatMap { Int($0) } ?? 0
        currentURI = known(fields["CurrentURI"])
        metadata = HegelStreamer.metadata(fields["CurrentURIMetaData"])
    }
}

public struct PositionInfo: Sendable, Equatable {
    public let track: Int?
    public let trackURI: String?
    public let durationSeconds: Double?
    public let relTimeSeconds: Double?
    public let metadata: DIDLObject?

    init(fields: [String: String]) {
        track = fields["Track"].flatMap { Int($0) }
        trackURI = known(fields["TrackURI"])
        durationSeconds = known(fields["TrackDuration"]).flatMap(HMS.parse)
        relTimeSeconds = known(fields["RelTime"]).flatMap(HMS.parse)
        metadata = HegelStreamer.metadata(fields["TrackMetaData"])
    }
}

public actor RendererReader {
    let descriptionURL: URL
    let http: any StreamerHTTP
    let trace: (@Sendable (String, Data) -> Void)?
    private var cached: DeviceDescription?

    public init(descriptionURL: URL, http: any StreamerHTTP = URLSessionStreamerHTTP(),
                trace: (@Sendable (String, Data) -> Void)? = nil) {
        self.descriptionURL = descriptionURL
        self.http = http
        self.trace = trace
    }

    public func description() async throws -> DeviceDescription {
        if let cached { return cached }
        let parsed = try await DeviceDescription.fetch(descriptionURL, http: http, trace: trace)
        cached = parsed
        return parsed
    }

    /// Fetches the description again and replaces the cached one, so the calls that follow use what was just read
    /// (the play guard's model check at every start, #67).
    public func freshDescription() async throws -> DeviceDescription {
        let parsed = try await DeviceDescription.fetch(descriptionURL, http: http, trace: trace)
        cached = parsed
        return parsed
    }

    public func transportInfo() async throws -> TransportInfo {
        TransportInfo(fields: try await read(.getTransportInfo, instance: true))
    }

    public func mediaInfo() async throws -> MediaInfo {
        MediaInfo(fields: try await read(.getMediaInfo, instance: true))
    }

    public func positionInfo() async throws -> PositionInfo {
        PositionInfo(fields: try await read(.getPositionInfo, instance: true))
    }

    public func volume() async throws -> Int {
        let fields = try await read(.getVolume, instance: true, master: true)
        guard let v = fields["CurrentVolume"].flatMap({ Int($0) }) else { throw StreamerError.malformed("CurrentVolume") }
        return v
    }

    public func mute() async throws -> Bool {
        let fields = try await read(.getMute, instance: true, master: true)
        return ["1", "true", "yes"].contains((fields["CurrentMute"] ?? "").lowercased())
    }

    public func protocolInfoSink() async throws -> [String] {
        let fields = try await read(.getProtocolInfo, instance: false)
        return (fields["Sink"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    public func currentTransportActions() async throws -> Set<String> {
        let fields = try await read(.getCurrentTransportActions, instance: true)
        return Set((fields["Actions"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    }

    private func read(_ action: ReadAction, instance: Bool, master: Bool = false) async throws -> [String: String] {
        let kind = action.serviceKind
        guard let service = try await description().service(kind) else { throw StreamerError.missingService(kind) }
        var arguments: [(String, String)] = instance ? [("InstanceID", "0")] : []
        if master { arguments.append(("Channel", "Master")) }
        return try await SOAPClient(http: http, trace: trace).call(action, on: service, arguments: arguments)
    }
}
