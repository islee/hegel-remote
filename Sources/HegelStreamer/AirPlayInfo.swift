// AirPlayInfo.swift: the AirPlay `GET /info` plist (port 7000), read only.
//
// Purpose: expose the `statusFlags` bit that tracked an AirPlay session on the H590, as a hint and nothing more.
// Context: bit 0x800 is "DeviceSupportsRelay" in the unofficial AirPlay spec and followed one on/off pair of an
//   AirPlay session on the amplifier (Docs/capabilities.md 3.3); it is a hint, not a guarantee. The plist is binary
//   or XML.
// Dependencies: Foundation (FoundationNetworking on Linux), StreamerHTTP.swift.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AirPlayInfo: Sendable, Equatable {
    public let model: String?
    public let name: String?
    public let statusFlags: Int

    public var sessionHint: Bool { statusFlags & 0x800 != 0 }

    public static func parse(plist: Data) -> AirPlayInfo? {
        guard let object = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let dict = object as? [String: Any], let flags = dict["statusFlags"] as? Int else { return nil }
        return AirPlayInfo(model: dict["model"] as? String, name: dict["name"] as? String, statusFlags: flags)
    }

    public static func fetch(_ url: URL, http: any StreamerHTTP = URLSessionStreamerHTTP()) async throws -> AirPlayInfo {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (rawBody, response) = try await http.perform(request)
        let body = try capped(rawBody)
        guard response.statusCode == 200 else { throw StreamerError.httpStatus(response.statusCode) }
        guard let info = parse(plist: body) else { throw StreamerError.malformed("AirPlay /info") }
        return info
    }
}
