// ContentDirectory.swift: read-only browse of one page of a DLNA media server's ContentDirectory.
//
// Purpose: `MediaServerReader` lists the folders and tracks under one object id; it can send no write.
// Context: one `Browse` per call and no tree walk; `count` is 1-100 so a page fits `maxBodyBytes`. Object ids and
//   titles come from the server and are untrusted. The description must be a MediaServer. `Result` is DIDL escaped
//   inside the SOAP body: the SOAP parser decodes it once, then `DIDLLite` parses it. `BrowseMetadata` sends
//   `RequestedCount 0` (UPnP ContentDirectory:1; not yet run against Plex). A page whose parsed objects disagree with
//   its `NumberReturned` throws `malformed("NumberReturned")`, checked after the count fields. `BrowseResult.nextStart`
//   gives the next page's StartingIndex (pages advance by NumberReturned) or nil. `mediaServerDescription()` checks the
//   device is a MediaServer with a ContentDirectory before any Browse is sent.
// Dependencies: Foundation, StreamerHTTP.swift, DeviceDescription.swift, DIDLLite.swift.
import Foundation

public struct BrowseResult: Sendable, Equatable {
    public let objects: [DIDLObject]
    public let numberReturned: Int
    public let totalMatches: Int
    public let updateID: Int?

    /// The StartingIndex of the page after one that began at `start`, or nil when this page is the last. Pages advance
    /// by the server's NumberReturned (servers may return fewer than requested while more remain); a page that
    /// returned nothing ends the walk, so a server reporting a TotalMatches it never delivers cannot loop a caller.
    public func nextStart(after start: Int) -> Int? {
        guard numberReturned > 0 else { return nil }
        let next = start + numberReturned
        return next < totalMatches ? next : nil
    }
}

public actor MediaServerReader {
    public static let maxCount = 100
    static let mediaServerPrefix = "urn:schemas-upnp-org:device:MediaServer:"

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

    public func browseChildren(of objectID: String, start: Int = 0, count: Int = 50) async throws -> BrowseResult {
        try Self.validate(objectID: objectID)
        guard start >= 0 else { throw StreamerError.malformed("start") }
        guard (1...Self.maxCount).contains(count) else { throw StreamerError.malformed("count") }
        return try await browse(objectID, flag: "BrowseDirectChildren", start: start, count: count)
    }

    public func browseMetadata(of objectID: String) async throws -> DIDLObject? {
        try Self.validate(objectID: objectID)
        return try await browse(objectID, flag: "BrowseMetadata", start: 0, count: 0).objects.first
    }

    /// An id is sent back to the server inside XML: bounded, and free of control characters.
    private static func validate(objectID: String) throws {
        guard !objectID.isEmpty, objectID.utf8.count <= 1024,
              !objectID.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw StreamerError.malformed("objectID")
        }
    }

    /// The description, checked to be a MediaServer with a ContentDirectory, before any Browse is sent.
    public func mediaServerDescription() async throws -> DeviceDescription {
        let description = try await description()
        guard description.deviceType.hasPrefix(Self.mediaServerPrefix) else {
            throw StreamerError.wrongDeviceType(description.deviceType)
        }
        guard description.service("ContentDirectory") != nil else { throw StreamerError.missingService("ContentDirectory") }
        return description
    }

    private func browse(_ objectID: String, flag: String, start: Int, count: Int) async throws -> BrowseResult {
        let description = try await mediaServerDescription()
        guard let service = description.service("ContentDirectory") else { throw StreamerError.missingService("ContentDirectory") }
        let fields = try await SOAPClient(http: http, trace: trace).call(.browse, on: service, arguments: [
            ("ObjectID", objectID), ("BrowseFlag", flag), ("Filter", "*"),
            ("StartingIndex", String(start)), ("RequestedCount", String(count)), ("SortCriteria", ""),
        ])
        guard let result = fields["Result"] else { throw StreamerError.malformed("Result") }
        func nonNegative(_ key: String) throws -> Int {
            guard let n = fields[key].flatMap({ Int($0) }), n >= 0 else { throw StreamerError.malformed(key) }
            return n
        }
        let numberReturned = try nonNegative("NumberReturned")
        let totalMatches = try nonNegative("TotalMatches")
        let objects = DIDLLite.parse(result)
        guard objects.count == numberReturned else { throw StreamerError.malformed("NumberReturned") }
        return BrowseResult(objects: objects, numberReturned: numberReturned,
                            totalMatches: totalMatches, updateID: fields["UpdateID"].flatMap { Int($0) })
    }
}
