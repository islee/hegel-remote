// PlaybackTarget.swift: the playback adapter: one protocol, targets as data, one driver per kind.
//
// Purpose: the Hegel IP protocol has NO transport commands (probed a-z on the real amp, 2026-11-16: only
//   p/i/v/m/r answer; everything else returns `-e.2`). Prev/Play-Pause/Next therefore go to whatever device
//   feeds the current input. The user maps each input to a `PlaybackTarget`; `PlaybackDrivers.make` picks the
//   driver for its kind. A new kind = one enum case + one driver, nothing else changes. Each driver declares the
//   commands it has a path for (`commands`); `PlaybackDrivers.rowCommands` is the one place that decides which
//   transport buttons a row may show. `NowPlayingLines` is the card's text, so views only lay it out.
// Context: pure model plus the registry. Drivers live beside this file. The "none" case is a real driver that
//   reports why it is disabled, so views have one code path.
// Dependencies: Foundation.
import Foundation

public enum PlaybackCommand: String, Codable, Sendable, CaseIterable {
    case previous, playPause, next, stop

    /// The order buttons appear in a row.
    public static let rowOrder: [PlaybackCommand] = [.previous, .playPause, .stop, .next]
}

/// Where playback commands for an input go. Stored per input in `InputSetting`.
public enum PlaybackTarget: Hashable, Sendable, Codable {
    /// Plexamp (headless or desktop) via its Plex Companion player API on `port` (32500 by default).
    case plexamp(host: String, port: Int)
    /// The Mac's own media keys; drives whatever app has the Now Playing session. macOS only.
    case macMediaKeys
    /// A UPnP renderer, read-only (`StreamerDriver`): the amp's own by default (Automatic), or any renderer given by
    /// its description URL; nothing is sent to it. `airPlayInfoURL` is the
    /// AirPlay `/info` that carries the session hint; nil where it must not be read.
    case ampStreamer(descriptionURL: String, airPlayInfoURL: String?)

    public static func plexamp(host: String) -> PlaybackTarget { .plexamp(host: host, port: 32500) }

    public var kind: Kind {
        switch self {
        case .plexamp: .plexamp
        case .macMediaKeys: .macMediaKeys
        case .ampStreamer: .ampStreamer
        }
    }

    public enum Kind: String, Codable, Sendable, CaseIterable, Identifiable {
        case plexamp, macMediaKeys, ampStreamer
        public var id: String { rawValue }
        public var displayName: String {
            switch self {
            case .plexamp: "Plexamp"
            case .macMediaKeys: "Mac media keys"
            case .ampStreamer: "Amp streamer (read-only)"
            }
        }
        /// Kinds the running platform can drive; the editor offers only these.
        public static var availableHere: [Kind] {
            #if os(macOS)
            return [.plexamp, .macMediaKeys, .ampStreamer]
            #else
            return [.plexamp, .ampStreamer]
            #endif
        }
    }

    /// Short caption for the playback row: "Plexamp at 192.168.1.50".
    public var caption: String {
        switch self {
        case .plexamp(let host, let port): port == 32500 ? "Plexamp at \(host)" : "Plexamp at \(host):\(port)"
        case .macMediaKeys: "Mac media keys"
        case .ampStreamer: "Amp streamer, read-only"
        }
    }
}

/// Who started what a streamer is playing.
public enum PlaybackOrigin: Hashable, Sendable {
    public enum Owner: Hashable, Sendable {
        /// Recorded by the push ledger (WS4); never produced before it.
        case own
        case foreign(host: String?)
    }
    case upnp(owner: Owner), airPlayHint, idle
}

public struct PlaybackState: Hashable, Sendable {
    public enum Phase: String, Sendable { case playing, paused, stopped }
    public var phase: Phase
    public var title: String?
    public var artist: String?
    public var album: String?
    public var formatLine: String?
    public var positionSeconds: Double?
    public var durationSeconds: Double?
    /// nil: the source does not say.
    public var origin: PlaybackOrigin?
    /// nil: the driver's set applies; a stateful source narrows it by state.
    public var commands: Set<PlaybackCommand>?
    public init(phase: Phase, title: String? = nil, artist: String? = nil, album: String? = nil, formatLine: String? = nil,
                positionSeconds: Double? = nil, durationSeconds: Double? = nil, origin: PlaybackOrigin? = nil,
                commands: Set<PlaybackCommand>? = nil) {
        self.phase = phase
        self.title = title
        self.artist = artist
        self.album = album
        self.formatLine = formatLine
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.origin = origin
        self.commands = commands
    }
    public var isPlaying: Bool { phase == .playing }

    /// "0:42 / 3:00" with a duration, "0:42" with a position only, nil without a position.
    public var positionLine: String? {
        guard let positionSeconds else { return nil }
        let position = Self.clock(positionSeconds)
        guard let durationSeconds, durationSeconds > 0 else { return position }
        return "\(position) / \(Self.clock(durationSeconds))"
    }

    /// "m:ss" under an hour, "h:mm:ss" from an hour; fractions are floored; a non-finite value reads as 0 and a huge
    /// one is clamped to 99 hours.
    public static func clock(_ seconds: Double) -> String {
        let total = seconds.isFinite ? Int(min(max(0, seconds), 99 * 3600).rounded(.down)) : 0
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// The now-playing card's text, so views only lay it out. The strings come from a device and are untrusted.
public struct NowPlayingLines: Hashable, Sendable {
    public static let airPlayHintChip = "AirPlay in use (hint)"
    public var title, subtitle, detail, chip: String?

    public init(title: String?, subtitle: String?, detail: String?, chip: String?) {
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.chip = chip
    }

    static let maxFieldLength = 200

    /// Device text made safe to show: newlines become spaces; control characters and the invisible or
    /// direction-changing code points (U+200B-200F, U+202A-202E, U+2066-2069, U+FEFF) are dropped; capped at
    /// `maxFieldLength` characters.
    static func clean(_ text: String) -> String {
        let spaced = text.unicodeScalars.map { "\n\r\u{2028}\u{2029}".unicodeScalars.contains($0) ? " " : String($0) }.joined()
        let kept = spaced.unicodeScalars.filter { scalar in
            guard scalar.properties.generalCategory != .control else { return false }
            switch scalar.value {
            case 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: return false
            default: return true
            }
        }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(maxFieldLength).description
    }

    /// nil for no state, an idle origin, or a state with nothing to show.
    public init?(_ state: PlaybackState?) {
        guard let state, state.origin != .idle else { return nil }
        if state.origin == .airPlayHint {
            self.init(title: nil, subtitle: nil, detail: nil, chip: Self.airPlayHintChip)
            return
        }
        func joined(_ parts: [String?]) -> String? {
            let kept = parts.compactMap { $0 }.filter { !$0.isEmpty }
            return kept.isEmpty ? nil : Self.clean(kept.joined(separator: " · "))
        }
        let title = state.title.map(Self.clean).flatMap { $0.isEmpty ? nil : $0 }
        let subtitle = joined([state.artist.map(Self.clean), state.album.map(Self.clean)])
        let detail = joined([state.formatLine.map(Self.clean), state.positionLine])
        guard title != nil || subtitle != nil || detail != nil else { return nil }
        self.init(title: title, subtitle: subtitle, detail: detail, chip: nil)
    }
}

/// One driver per `PlaybackTarget.Kind`. Everything is async because every real driver talks to a device.
public protocol PlaybackDriver: Sendable {
    /// nil when the driver can act; otherwise the one-line reason the playback row shows disabled.
    var unavailableReason: String? { get }
    /// Whether `poll()` can report state (Plexamp can; media keys cannot).
    var reportsState: Bool { get }
    /// The commands `send(_:)` can carry out; no default, every driver states its own.
    var commands: Set<PlaybackCommand> { get }
    func send(_ command: PlaybackCommand) async throws
    func poll() async throws -> PlaybackState?
}

/// The disabled row: no target for this input, or a target this platform cannot drive.
public struct UnavailablePlaybackDriver: PlaybackDriver {
    public let unavailableReason: String?
    public let reportsState = false
    public let commands: Set<PlaybackCommand> = []
    public init(reason: String) { unavailableReason = reason }
    public func send(_ command: PlaybackCommand) async throws { throw PlaybackError.unavailable(unavailableReason ?? "") }
    public func poll() async throws -> PlaybackState? { nil }
}

public enum PlaybackError: Error, Equatable, Sendable {
    case unavailable(String)
    case badURL(String)
    case httpStatus(Int)
}

/// What a driver may need beyond its target. Fields are added by the workstream that consumes them.
public struct PlaybackContext: Sendable {
    public var http: any HTTPClient
    public var clientID: String
    public var ampAddress: AmpAddress?

    public init(http: any HTTPClient, clientID: String, ampAddress: AmpAddress? = nil) {
        self.http = http
        self.clientID = clientID
        self.ampAddress = ampAddress
    }
}

public enum PlaybackDrivers {
    public static let noTargetReason = "No playback target for this input. Map one in Settings > Inputs."
    public static let commandNotInRowReason = "That control is not available for this source."

    /// The one place that maps a target to its driver.
    public static func make(_ target: PlaybackTarget?, context: PlaybackContext) -> any PlaybackDriver {
        guard let target else { return UnavailablePlaybackDriver(reason: noTargetReason) }
        switch target {
        case .plexamp(let host, let port):
            return PlexampDriver(host: host, port: port, http: context.http, clientID: context.clientID)
        case .macMediaKeys:
            #if os(macOS)
            return MacMediaKeysDriver()
            #else
            return UnavailablePlaybackDriver(reason: "Mac media keys work only in the Mac app.")
            #endif
        case .ampStreamer(let description, let info):
            guard let url = URL(string: description), url.scheme == "http", url.host != nil else {
                return UnavailablePlaybackDriver(reason: "The streamer address is not a valid http URL.")
            }
            return StreamerDriver(descriptionURL: url, airPlayInfoURL: info.flatMap { URL(string: $0) }, http: context.http)
        }
    }

    /// Owner rule P14: a transport button only where the source has a command path for it and, when the source can
    /// report state, only once it has reported one (narrowed by that state's set). A source that cannot report state
    /// (Mac media keys) shows its whole path. Ordered for the row.
    public static func rowCommands(driver: any PlaybackDriver, state: PlaybackState?) -> [PlaybackCommand] {
        guard driver.unavailableReason == nil else { return [] }
        let allowed: Set<PlaybackCommand>
        if driver.reportsState {
            guard let state else { return [] }
            allowed = state.commands.map { $0.intersection(driver.commands) } ?? driver.commands
        } else {
            allowed = driver.commands
        }
        return PlaybackCommand.rowOrder.filter(allowed.contains)
    }
}
