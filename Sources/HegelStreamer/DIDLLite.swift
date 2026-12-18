// DIDLLite.swift: DIDL-Lite metadata parsing and the one-line format summary.
//
// Purpose: turn the metadata a renderer reports (title, artist, `res` attributes) into values, and `FormatLine.make`
//   into a line such as "FLAC · 24-bit / 96 kHz · 2 ch".
// Context: matched by local name because some renderers omit namespace declarations; a malformed document yields no
//   objects. Parse only: writing DIDL is out of scope for this target. UPnP `bitrate` is bytes per second.
// Dependencies: Foundation, SOAP.swift (XMLNode), AVTransport.swift (HMS).
import Foundation

public struct DIDLResource: Sendable, Equatable {
    public let url: String
    public let protocolInfo: String
    public let mime: String
    public let durationSeconds: Double?
    public let bitrate: Int?
    public let sampleFrequency: Int?
    public let bitsPerSample: Int?
    public let channels: Int?
    public let size: Int64?
}

public struct DIDLObject: Sendable, Equatable {
    public let id: String
    public let parentID: String
    public let isContainer: Bool
    public let upnpClass: String
    public let title: String?
    public let artist: String?
    public let album: String?
    public let albumArtURI: String?
    public let trackNumber: Int?
    public let childCount: Int?
    public let resources: [DIDLResource]
}

public enum DIDLLite {
    public static func parse(_ xml: String) -> [DIDLObject] {
        guard let root = XMLNode.parse(Data(xml.utf8)) else { return [] }
        return root.children.compactMap { node in
            node.name == "item" || node.name == "container" ? object(node) : nil
        }
    }

    private static func object(_ node: XMLNode) -> DIDLObject {
        func text(_ name: String) -> String? { node.childText(name).flatMap { $0.isEmpty ? nil : $0 } }
        return DIDLObject(
            id: node.attributes["id"] ?? "", parentID: node.attributes["parentID"] ?? "", isContainer: node.name == "container",
            upnpClass: text("class") ?? "", title: text("title"), artist: text("artist") ?? text("creator"),
            album: text("album"), albumArtURI: text("albumArtURI"), trackNumber: text("originalTrackNumber").flatMap { Int($0) },
            childCount: node.attributes["childCount"].flatMap { Int($0) },
            resources: node.children.filter { $0.name == "res" }.map(resource))
    }

    private static func resource(_ node: XMLNode) -> DIDLResource {
        let info = node.attributes["protocolInfo"] ?? ""
        let fields = info.split(separator: ":", omittingEmptySubsequences: false)
        let rawMime = fields.count > 2 ? String(fields[2]) : ""
        let mime = (rawMime.split(separator: ";").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        func int(_ key: String) -> Int? { node.attributes[key].flatMap { Int($0) } }
        return DIDLResource(
            url: node.text.trimmingCharacters(in: .whitespacesAndNewlines), protocolInfo: info, mime: mime,
            durationSeconds: node.attributes["duration"].flatMap(HMS.parse), bitrate: int("bitrate"),
            sampleFrequency: int("sampleFrequency"), bitsPerSample: int("bitsPerSample"), channels: int("nrAudioChannels"),
            size: node.attributes["size"].flatMap { Int64($0) })
    }
}

public enum FormatLine {
    static let codecs: [String: String] = [
        "audio/flac": "FLAC", "audio/x-flac": "FLAC", "audio/wav": "WAV", "audio/x-wav": "WAV", "audio/l16": "PCM",
        "audio/mpeg": "MP3", "audio/mp4": "AAC", "audio/vnd.dlna.adts": "AAC", "audio/aac": "AAC",
        "application/ogg": "OGG", "audio/x-ms-wma": "WMA",
    ]
    static let lossless: Set<String> = ["FLAC", "WAV", "PCM"]

    public static func isLossless(_ res: DIDLResource) -> Bool { lossless.contains(codec(res.mime)) }

    private static func codec(_ mime: String) -> String {
        codecs[mime] ?? mime.split(separator: "/").last.map { $0.uppercased() } ?? "?"
    }

    public static func make(_ res: DIDLResource) -> String {
        let codec = codec(res.mime)
        var parts = [codec]
        if lossless.contains(codec) {
            let sample = [res.bitsPerSample.map { "\($0)-bit" }, res.sampleFrequency.map { "\(kHz($0)) kHz" }]
            let joined = sample.compactMap { $0 }.joined(separator: " / ")
            if !joined.isEmpty { parts.append(joined) }
            if let ch = res.channels { parts.append("\(ch) ch") }
        } else if let bytesPerSecond = res.bitrate {
            parts.append("\(Int((Double(bytesPerSecond) * 8 / 1000).rounded())) kbps")
        }
        return parts.joined(separator: " · ")
    }

    private static func kHz(_ hz: Int) -> String { String(format: "%g", Double(hz) / 1000) }
}
