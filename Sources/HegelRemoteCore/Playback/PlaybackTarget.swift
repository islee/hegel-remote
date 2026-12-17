// PlaybackTarget.swift: the playback adapter: one protocol, targets as data, one driver per kind.
//
// Purpose: the Hegel IP protocol has NO transport commands (probed a-z on the real amp, 2026-11-16: only
//   p/i/v/m/r answer; everything else returns `-e.2`). Prev/Play-Pause/Next therefore go to whatever device
//   feeds the current input. The user maps each input to a `PlaybackTarget`; `PlaybackDrivers.make` picks the
//   driver for its kind. A new kind = one enum case + one driver, nothing else changes. Each driver declares the
//   commands it has a path for (`commands`); `PlaybackDrivers.rowCommands` is the one place that decides which
//   transport buttons a row may show.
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

    public static func plexamp(host: String) -> PlaybackTarget { .plexamp(host: host, port: 32500) }

    public var kind: Kind {
        switch self {
        case .plexamp: .plexamp
        case .macMediaKeys: .macMediaKeys
        }
    }

    public enum Kind: String, Codable, Sendable, CaseIterable, Identifiable {
        case plexamp, macMediaKeys
        public var id: String { rawValue }
        public var displayName: String {
            switch self {
            case .plexamp: "Plexamp"
            case .macMediaKeys: "Mac media keys"
            }
        }
        /// Kinds the running platform can drive; the editor offers only these.
        public static var availableHere: [Kind] {
            #if os(macOS)
            return [.plexamp, .macMediaKeys]
            #else
            return [.plexamp]
            #endif
        }
    }

    /// Short caption for the playback row: "Plexamp at 192.168.0.187".
    public var caption: String {
        switch self {
        case .plexamp(let host, let port): port == 32500 ? "Plexamp at \(host)" : "Plexamp at \(host):\(port)"
        case .macMediaKeys: "Mac media keys"
        }
    }
}

public struct PlaybackState: Hashable, Sendable {
    public enum Phase: String, Sendable { case playing, paused, stopped }
    public var phase: Phase
    public var title: String?
    /// nil: the driver's set applies; a stateful source narrows it by state.
    public var commands: Set<PlaybackCommand>?
    public init(phase: Phase, title: String? = nil, commands: Set<PlaybackCommand>? = nil) {
        self.phase = phase
        self.title = title
        self.commands = commands
    }
    public var isPlaying: Bool { phase == .playing }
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
