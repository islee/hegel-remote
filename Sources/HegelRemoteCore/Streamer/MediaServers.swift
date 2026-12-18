// MediaServers.swift: saved DLNA media servers, and turning what the user typed into one.
//
// Purpose: `SavedMediaServer` is what the Library remembers; `MediaServers.resolve` accepts a host or a full http
//   description URL, checks the device really is a MediaServer with a ContentDirectory, and returns the normalised
//   entry. It reads only, through HegelStreamer's `MediaServerReader` (every request runs the egress policy).
// Context: the amp-host rule differs from #43 on purpose. A custom button can POST an arbitrary body to the amp's
//   renderer port, so #43 refuses the amp's host at any port. The library sends only description GETs and Browse
//   reads, and a Browse goes out only after the description says MediaServer, so the amp's renderer description is
//   rejected before any POST. The one hazard left is HTTP bytes sent to the amp's IP control port. So:
//   (a) host mode, typed host = the amp host (normalised as #43): refused;
//   (b) URL mode, URL host = amp host and URL port = the amp's IP control port: refused before any request;
//   (c) URL mode, amp host on another port: allowed to the MediaServer check (this also keeps the fakeamp demo, where
//   the amp and the fake server share the loopback host, working).
//   The rule is applied when a server is added and again before every page (`refusal(for:ampAddress:)`).
//   Another name or address for the amp (DNS alias, IPv4 vs IPv6) is not detected (as #43, owner-accepted).
// Dependencies: Foundation, HegelStreamer (MediaServerReader), InputSettings (`PlaybackChoiceForm.httpURL`),
//   HTTPClient (`HTTPRequestSpec.normalizedHost`), AmpAddress, PlaybackTarget (`NowPlayingLines.clean`).
import Foundation
import HegelStreamer

public struct SavedMediaServer: Hashable, Sendable, Codable, Identifiable {
    /// Normalised by `PlaybackChoiceForm.httpURL`.
    public let descriptionURL: String
    /// The cleaned friendlyName at add time, else the URL host.
    public let name: String
    public var id: String { descriptionURL }

    public init(descriptionURL: String, name: String) {
        self.descriptionURL = descriptionURL
        self.name = name
    }
}

/// Where a known server publishes its description, for an add by host. Only verified rows: Plex [L 2026-12-17].
public struct KnownServerPath: Hashable, Sendable {
    public let label: String
    public let port: Int
    public let path: String

    public init(label: String, port: Int, path: String) {
        self.label = label
        self.port = port
        self.path = path
    }

    public static let all: [KnownServerPath] = [
        KnownServerPath(label: "Plex Media Server (DLNA)", port: 32469, path: "/DeviceDescription.xml")
    ]
}

public enum MediaServerRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    case notAnAddress, hasQuery, ampHost, notAMediaServer(String), noContentDirectory, noServerFound, unreachable

    public var description: String {
        switch self {
        case .notAnAddress: "Type a host name or address, or a full http:// description URL (no user name or password)."
        case .hasQuery: "Leave out the query (anything after ?)."
        case .ampHost: "That is the amplifier's address. Add the media server's address."
        case .notAMediaServer(let type): "That device is not a media server (\(type))."
        case .noContentDirectory: "That media server offers no browsable library."
        case .noServerFound: "No media server answered on that host. Try its full description URL."
        case .unreachable: "No device description came back from that URL."
        }
    }
}

public enum MediaServers {
    /// The server a typed host or URL names. Throws `MediaServerRefusal` only.
    public static func resolve(_ typed: String, ampAddress: AmpAddress?, http: any StreamerHTTP,
                               paths: [KnownServerPath] = KnownServerPath.all) async throws -> SavedMediaServer {
        let s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.contains("://") {
            guard let normal = PlaybackChoiceForm.httpURL(s), let url = URL(string: normal) else { throw MediaServerRefusal.notAnAddress }
            guard url.query == nil else { throw MediaServerRefusal.hasQuery }
            if let refusal = refusal(for: url, ampAddress: ampAddress) { throw refusal }
            do {
                let description = try await MediaServerReader(descriptionURL: url, http: http).mediaServerDescription()
                return SavedMediaServer(descriptionURL: normal, name: name(description.friendlyName, fallback: url))
            } catch StreamerError.wrongDeviceType(let type) {
                throw MediaServerRefusal.notAMediaServer(NowPlayingLines.clean(type))
            } catch StreamerError.missingService {
                throw MediaServerRefusal.noContentDirectory
            } catch {
                throw MediaServerRefusal.unreachable
            }
        }
        guard let host = typedHost(s) else { throw MediaServerRefusal.notAnAddress }
        if let ampAddress, HTTPRequestSpec.normalizedHost(host) == HTTPRequestSpec.normalizedHost(ampAddress.host) {
            throw MediaServerRefusal.ampHost
        }
        for row in paths {
            guard let normal = PlaybackChoiceForm.httpURL("http://\(s):\(row.port)\(row.path)"), let url = URL(string: normal),
                  refusal(for: url, ampAddress: ampAddress) == nil else { continue }
            if let description = try? await MediaServerReader(descriptionURL: url, http: http).mediaServerDescription() {
                return SavedMediaServer(descriptionURL: normal, name: name(description.friendlyName, fallback: url))
            }
        }
        throw MediaServerRefusal.noServerFound
    }

    /// `.ampHost` when `url` is the amp's host at its IP control port (rule b), else nil; with no amp configured, any URL at
    /// the standard control port (50001). Applied before every request.
    public static func refusal(for url: URL, ampAddress: AmpAddress?) -> MediaServerRefusal? {
        guard let ampAddress else { return url.port == Int(AmpAddress.defaultPort) ? .ampHost : nil }
        guard let host = url.host(percentEncoded: false) else { return nil }
        let sameHost = HTTPRequestSpec.normalizedHost(host) == HTTPRequestSpec.normalizedHost(ampAddress.host)
        return sameHost && (url.port ?? 80) == Int(ampAddress.port) ? .ampHost : nil
    }

    /// The host of a bare typed host (no port, path, query, user or password; an IPv6 literal bracketed), else nil.
    private static func typedHost(_ s: String) -> String? {
        guard !s.isEmpty, !s.contains(where: { "/@?#".contains($0) || $0.isWhitespace }),
              let c = URLComponents(string: "http://" + s), let host = c.host, !host.isEmpty, c.port == nil,
              c.path.isEmpty, c.query == nil, c.fragment == nil, c.user == nil, c.password == nil else { return nil }
        return host
    }

    private static func name(_ friendlyName: String, fallback url: URL) -> String {
        let cleaned = NowPlayingLines.clean(friendlyName)
        return cleaned.isEmpty ? (url.host(percentEncoded: false) ?? url.absoluteString) : cleaned
    }
}
