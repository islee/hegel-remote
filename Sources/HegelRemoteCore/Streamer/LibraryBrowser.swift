// LibraryBrowser.swift: the read-only media library: saved servers, lazily paged containers, playability per track.
//
// Purpose: `LibraryBrowser` owns the server list (over `SettingsStore.mediaServers`), adds a server from typed text and
//   hands out one `LibraryPage` per container. A page loads one Browse per `loadMore()`, only on demand and never
//   ahead: the view asks for the next page when its last row appears. Each track carries the resource the amp can
//   play (`ResourcePicker`) or the reason it cannot. Nothing here plays, pushes or writes.
// Context: lazy by design: opening a container sends one Browse; a page advances by the server's NumberReturned
//   (`BrowseResult.nextStart`); a container holds at most `maxLoadedNodes` nodes (#59). TotalMatches 0 with a full
//   page means "unknown" (UPnP), so paging continues until a short page. The sink (what the amp's renderer accepts)
//   is read once per (amp host, model) for the browser's life from the model row's streamer, with the row's recorded
//   list as the fallback; a fallback result is retried by the first load of a server's root only. A node is
//   identified by its position, never by the server's object id (untrusted, may repeat). Device text is cleaned
//   (`NowPlayingLines.clean`) before it leaves this file. Rule (b) of `MediaServers` is applied before every page.
// Dependencies: Foundation, Observation, HegelStreamer (readers, DIDL), MediaServers, SettingsStore,
//   ModelCapabilities, PlaybackTarget (`NowPlayingLines`, `PlaybackState.clock`).
import Foundation
import HegelStreamer

public struct LibraryRoute: Hashable, Sendable {
    public let server: SavedMediaServer
    public let objectID: String
    public let title: String

    public init(server: SavedMediaServer, objectID: String, title: String) {
        self.server = server
        self.objectID = objectID
        self.title = title
    }

    public static func root(_ server: SavedMediaServer) -> LibraryRoute {
        LibraryRoute(server: server, objectID: "0", title: server.name)
    }
}

public struct LibraryContainer: Hashable, Sendable {
    public let objectID: String
    public let title: String
    public let childCount: Int?
}

public struct LibraryTrack: Equatable, Sendable {
    public let objectID: String
    public let title: String
    /// Artist · album.
    public let subtitle: String?
    /// Format line · duration clock, from the picked resource.
    public let detail: String?
    /// The picked resource; nil when unavailable.
    public let resource: DIDLResource?
    public let unavailableReason: String?
}

public enum LibraryNode: Equatable, Sendable { case container(LibraryContainer), track(LibraryTrack) }

public struct SinkFormat: Hashable, Sendable {
    public let mime: String
    public let rate: Int?
    public let channels: Int?
}

public enum ResourcePick: Equatable, Sendable { case resource(DIDLResource), unavailable(String) }

public enum ResourcePicker {
    /// The `http-get` entries of a renderer's Sink: the lower-cased mime and, for L16, its rate and channels.
    public static func sink(_ protocolInfo: [String]) -> [SinkFormat] {
        protocolInfo.compactMap { entry in
            let fields = entry.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 4, fields[0].lowercased() == "http-get" else { return nil }
            let parts = fields[2].split(separator: ";", omittingEmptySubsequences: false)
            let mime = parts.first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            func value(_ key: String) -> Int? {
                parts.dropFirst().compactMap { part -> Int? in
                    let pair = part.split(separator: "=", maxSplits: 1)
                    guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == key else { return nil }
                    return Int(pair[1].trimmingCharacters(in: .whitespaces))
                }.first
            }
            return SinkFormat(mime: mime, rate: value("rate"), channels: value("channels"))
        }
    }

    /// Streamable resources only; then those the sink accepts (all when `sink` is nil); originals before transcodes,
    /// then lossless before lossy, document order breaking ties.
    public static func pick(_ resources: [DIDLResource], sink: [SinkFormat]?) -> ResourcePick {
        let streamable = resources.filter { res in
            guard fields(res.protocolInfo).first?.lowercased() == "http-get", let url = URL(string: res.url),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host(percentEncoded: false), !host.isEmpty else { return false }
            return true
        }
        guard !streamable.isEmpty else { return .unavailable("No streamable file on the server.") }
        let candidates = sink.map { formats in streamable.filter { res in formats.contains { accepts($0, res) } } } ?? streamable
        guard !candidates.isEmpty else {
            var codecs: [String] = []
            for res in streamable {
                let codec = FormatLine.make(res).components(separatedBy: " · ").first ?? ""
                if !codecs.contains(codec) { codecs.append(codec) }
            }
            return .unavailable("The amplifier cannot play \(codecs.joined(separator: ", ")).")
        }
        let ranked = candidates.enumerated().sorted { a, b in
            let ka = (isTranscode(a.element) ? 1 : 0, FormatLine.isLossless(a.element) ? 0 : 1, a.offset)
            let kb = (isTranscode(b.element) ? 1 : 0, FormatLine.isLossless(b.element) ? 0 : 1, b.offset)
            return ka < kb
        }
        return .resource(ranked[0].element)
    }

    private static func fields(_ protocolInfo: String) -> [Substring] {
        protocolInfo.split(separator: ":", omittingEmptySubsequences: false)
    }

    private static func isTranscode(_ res: DIDLResource) -> Bool {
        let all = fields(res.protocolInfo)
        return all.count > 3 && all[3].split(separator: ";").contains("DLNA.ORG_CI=1")
    }

    private static func accepts(_ format: SinkFormat, _ res: DIDLResource) -> Bool {
        guard res.mime == format.mime else { return false }
        guard res.mime == "audio/l16" else { return true }
        let rate = res.sampleFrequency ?? fields(res.protocolInfo).dropFirst(2).first.flatMap { field in
            field.split(separator: ";").dropFirst().compactMap { part -> Int? in
                let pair = part.split(separator: "=", maxSplits: 1)
                return pair.count == 2 && pair[0].lowercased() == "rate" ? Int(pair[1]) : nil
            }.first
        }
        return (format.rate == nil || rate == nil || format.rate == rate)
            && (format.channels == nil || res.channels == nil || format.channels == res.channels)
    }
}

@MainActor @Observable
public final class LibraryBrowser {
    public static let pageSize = MediaServerReader.maxCount
    /// The most nodes one container loads (#59); past it `canLoadMore` is false.
    public static let maxLoadedNodes = 5000
    static let fallbackNote = "Checked against the model's known formats: the amplifier's streamer did not answer."
    static let notCheckedNote = "Playability not checked: no amplifier streamer is set up."

    public let settings: SettingsStore
    public private(set) var isAdding = false
    public private(set) var addError: String?
    /// Shown above track lists when tracks are not checked against the amp's live sink; nil when they are.
    public private(set) var sinkNote: String?

    @ObservationIgnored let http: any HTTPClient
    @ObservationIgnored private let knownPaths: [KnownServerPath]
    @ObservationIgnored private let capabilities: [ModelCapabilities]
    @ObservationIgnored private var readers: [String: MediaServerReader] = [:]
    @ObservationIgnored private var sinkCache: [SinkKey: Task<SinkResult, Never>] = [:]
    @ObservationIgnored private var fallbackKeys: Set<SinkKey> = []

    private struct SinkKey: Hashable { let host: String?, modelID: String? }
    private struct SinkResult: Sendable { let formats: [SinkFormat]?, note: String? }

    public init(settings: SettingsStore, http: any HTTPClient = URLSessionHTTPClient(),
                knownPaths: [KnownServerPath] = KnownServerPath.all,
                capabilities: [ModelCapabilities] = ModelCapabilities.all) {
        self.settings = settings
        self.http = http
        self.knownPaths = knownPaths
        self.capabilities = capabilities
    }

    public var servers: [SavedMediaServer] { settings.mediaServers }

    /// Adds the server unless refused; true on success. A server already saved (same URL) is not added twice (true).
    public func addServer(_ typed: String) async -> Bool {
        guard !isAdding else { return false }
        isAdding = true
        defer { isAdding = false }
        do {
            let server = try await MediaServers.resolve(typed, ampAddress: settings.ampAddress, http: http, paths: knownPaths)
            if !settings.mediaServers.contains(where: { $0.descriptionURL == server.descriptionURL }) {
                settings.mediaServers.append(server)
            }
            addError = nil
            return true
        } catch let refusal as MediaServerRefusal {
            addError = refusal.description
        } catch {
            addError = MediaServerRefusal.unreachable.description
        }
        return false
    }

    public func removeServer(_ server: SavedMediaServer) {
        settings.mediaServers.removeAll { $0.descriptionURL == server.descriptionURL }
        readers[server.descriptionURL] = nil
    }

    /// A new page; it loads nothing until `loadMore()`.
    public func page(_ route: LibraryRoute) -> LibraryPage { LibraryPage(route: route, browser: self) }

    func reader(for server: SavedMediaServer, url: URL) -> MediaServerReader {
        if let reader = readers[server.descriptionURL] { return reader }
        let reader = MediaServerReader(descriptionURL: url, http: http)
        readers[server.descriptionURL] = reader
        return reader
    }

    func dropFallbackSink() {
        for key in fallbackKeys { sinkCache[key] = nil }
        fallbackKeys = []
    }

    /// What the amp's renderer accepts, read once per (amp host, model); nil means nothing is greyed.
    func sinkFormats() async -> [SinkFormat]? {
        let address = settings.ampAddress
        let key = SinkKey(host: address?.host, modelID: address?.modelID)
        let task: Task<SinkResult, Never>
        if let cached = sinkCache[key] {
            task = cached
        } else {
            let (http, capabilities) = (http, capabilities)
            task = Task { await Self.readSink(host: key.host, modelID: key.modelID, http: http, capabilities: capabilities) }
            sinkCache[key] = task
        }
        let result = await task.value
        if result.note != nil { fallbackKeys.insert(key) }
        sinkNote = result.note
        return result.formats
    }

    private static func readSink(host: String?, modelID: String?, http: any HTTPClient,
                                 capabilities: [ModelCapabilities]) async -> SinkResult {
        let spec = ModelCapabilities.exactMatch(modelID, in: capabilities)?.streamer
        guard let spec, let host, !host.trimmingCharacters(in: .whitespaces).isEmpty,
              case .ampStreamer(let description, _) = spec.target(ampHost: host), let url = URL(string: description) else {
            return SinkResult(formats: nil, note: notCheckedNote)
        }
        if let answer = try? await RendererReader(descriptionURL: url, http: http).protocolInfoSink() {
            let formats = ResourcePicker.sink(answer)
            if !formats.isEmpty { return SinkResult(formats: formats, note: nil) }
        }
        guard !spec.sinkProtocolInfo.isEmpty else { return SinkResult(formats: nil, note: notCheckedNote) }
        return SinkResult(formats: ResourcePicker.sink(spec.sinkProtocolInfo), note: fallbackNote)
    }

    /// Objects to nodes: a container with an empty id is dropped; an item is checked against `sink`.
    static func nodes(from objects: [DIDLObject], sink: [SinkFormat]?) -> [LibraryNode] {
        func clean(_ text: String?) -> String { text.map(NowPlayingLines.clean) ?? "" }
        return objects.compactMap { object -> LibraryNode? in
            let title = clean(object.title).isEmpty ? "Untitled" : clean(object.title)
            if object.isContainer {
                guard !object.id.isEmpty else { return nil }
                return .container(LibraryContainer(objectID: object.id, title: title, childCount: object.childCount))
            }
            let parts = [clean(object.artist), clean(object.album)].filter { !$0.isEmpty }
            let subtitle = parts.isEmpty ? nil : parts.joined(separator: " · ")
            func track(_ resource: DIDLResource?, _ reason: String?, _ detail: String?) -> LibraryNode {
                .track(LibraryTrack(objectID: object.id, title: title, subtitle: subtitle, detail: detail,
                                    resource: resource, unavailableReason: reason))
            }
            guard object.upnpClass.hasPrefix("object.item.audioItem") else { return track(nil, "Not an audio track.", nil) }
            switch ResourcePicker.pick(object.resources, sink: sink) {
            case .unavailable(let reason):
                return track(nil, reason, nil)
            case .resource(let res):
                var detail = FormatLine.make(res)
                if let seconds = res.durationSeconds, seconds > 0 { detail += " · " + PlaybackState.clock(seconds) }
                return track(res, nil, detail)
            }
        }
    }
}

@MainActor @Observable
public final class LibraryPage {
    public let route: LibraryRoute
    public private(set) var nodes: [LibraryNode] = []
    public private(set) var totalMatches: Int?
    public private(set) var isLoading = false
    public private(set) var error: String?
    /// Completed loads (a cancelled one does not count); a view keys its pager task on it, so a page that adds no row
    /// still re-evaluates the pager.
    public private(set) var loadCount = 0
    @ObservationIgnored private var next: Int? = 0
    @ObservationIgnored private unowned let browser: LibraryBrowser

    init(route: LibraryRoute, browser: LibraryBrowser) {
        self.route = route
        self.browser = browser
    }

    /// True before the first page and while the server reports more; false after an error or at the node ceiling.
    public var canLoadMore: Bool { error == nil && next != nil && nodes.count < LibraryBrowser.maxLoadedNodes }

    /// Shown instead of the pager when the ceiling stopped the load.
    public var ceilingNote: String? {
        guard error == nil, next != nil, nodes.count >= LibraryBrowser.maxLoadedNodes else { return nil }
        return "More items not shown (limit \(LibraryBrowser.maxLoadedNodes))."
    }

    /// Loads the next page. No-op while a load runs, after an error, or when no page is left. A cancelled load changes
    /// nothing (no error, same position), so the next call retries. A page that adds no node ends paging.
    public func loadMore() async {
        guard canLoadMore, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        guard let url = URL(string: route.server.descriptionURL) else {
            error = "That device is not a media server any more."
            return
        }
        if let refusal = MediaServers.refusal(for: url, ampAddress: browser.settings.ampAddress) {
            error = refusal.description
            return
        }
        let start = next ?? 0
        if route.objectID == "0", nodes.isEmpty, start == 0 { browser.dropFallbackSink() }
        do {
            let reader = browser.reader(for: route.server, url: url)
            let result = try await reader.browseChildren(of: route.objectID, start: start, count: LibraryBrowser.pageSize)
            let formats = await browser.sinkFormats()
            if Task.isCancelled { return }
            let room = LibraryBrowser.maxLoadedNodes - nodes.count
            let added = LibraryBrowser.nodes(from: result.objects, sink: formats).prefix(room)
            nodes += added
            loadCount += 1
            totalMatches = result.totalMatches
            var following = result.nextStart(after: start)
            if following == nil, result.totalMatches == 0, result.numberReturned == LibraryBrowser.pageSize {
                following = start + result.numberReturned
            }
            next = added.isEmpty ? nil : following
        } catch {
            if Self.isCancellation(error) || Task.isCancelled { return }
            self.error = Self.message(for: error)
        }
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private static func message(for error: any Error) -> String {
        switch error {
        case let refusal as EgressRefusal: return refusal.description
        case let streamer as StreamerError:
            switch streamer {
            case .httpStatus: return "The media server did not answer this page."
            case .soapFault: return "The media server refused this page."
            case .wrongDeviceType, .missingService: return "That device is not a media server any more."
            case .malformed, .bodyTooLarge, .notADevice: return "The media server sent a page this app cannot read."
            }
        default: return "The media server did not answer this page."
        }
    }
}
