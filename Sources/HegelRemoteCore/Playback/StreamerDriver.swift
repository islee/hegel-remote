// StreamerDriver.swift: read-only observer of the amp's own UPnP renderer (the "Amp streamer" target).
//
// Purpose: show what the amp's streamer is doing, started by any control point: title, artist, album, format line
//   and position for a UPnP stream, or an AirPlay hint when only the AirPlay status bit says so. The driver itself
//   is read-only: it never pushes and exposes no commands; every read goes through HegelStreamer's `RendererReader`
//   and `AirPlayInfo.fetch`, which can send no write. It is not the only Core code near the renderer: the play
//   guard's `RendererTransport` (Streamer/) is the one writer, and this driver never uses it.
// Context: poll precedence is active UPnP (playing, transitioning, paused), then the AirPlay hint, then a stopped
//   UPnP item, then idle. Captures show the 0x800 status bit set while the transport reads NO_MEDIA_PRESENT; if the
//   bit can also be set while UPnP plays, checking the hint first would hide every UPnP card. During AirPlay the
//   transport reads NO_MEDIA_PRESENT, so UPnP-first loses nothing. A failing `/info` counts as no hint.
// Dependencies: HegelStreamer (RendererReader, AirPlayInfo, FormatLine), HTTPClient, PlaybackTarget.
import Foundation
import HegelStreamer

public struct StreamerDriver: PlaybackDriver {
    public static let readOnlyReason = "The streamer is shown read-only; control it from the app that started playback."
    public let unavailableReason: String? = nil
    public let reportsState = true
    public let commands: Set<PlaybackCommand> = []
    let reader: RendererReader
    let airPlayInfoURL: URL?
    let http: any HTTPClient

    public init(descriptionURL: URL, airPlayInfoURL: URL?, http: any HTTPClient) {
        self.reader = RendererReader(descriptionURL: descriptionURL, http: http)
        self.airPlayInfoURL = airPlayInfoURL
        self.http = http
    }

    public func send(_ command: PlaybackCommand) async throws {
        throw PlaybackError.unavailable(Self.readOnlyReason)
    }

    public func poll() async throws -> PlaybackState? {
        let transport = try await reader.transportInfo()
        switch transport.state {
        case .playing, .transitioning:
            if let state = try await upnp(phase: .playing) { return state }
        case .paused:
            if let state = try await upnp(phase: .paused) { return state }
        default:
            break
        }
        if let url = airPlayInfoURL, (try? await AirPlayInfo.fetch(url, http: http))?.sessionHint == true {
            return PlaybackState(phase: .stopped, origin: .airPlayHint, commands: [])
        }
        if transport.state == .stopped, let state = try await upnp(phase: .stopped) { return state }
        return PlaybackState(phase: .stopped, origin: .idle, commands: [])
    }

    /// The renderer's item as a state; nil when the phase is stopped and there is no item URI.
    private func upnp(phase: PlaybackState.Phase) async throws -> PlaybackState? {
        let position = try await reader.positionInfo()
        let media = try await reader.mediaInfo()
        let meta = position.metadata ?? media.metadata
        let uri = position.trackURI ?? media.currentURI
        if phase == .stopped && uri == nil { return nil }
        let trackDuration = position.durationSeconds.flatMap { $0 > 0 ? $0 : nil }
        return PlaybackState(
            phase: phase, title: meta?.title, artist: meta?.artist, album: meta?.album,
            formatLine: meta?.resources.first.map(FormatLine.make),
            positionSeconds: position.relTimeSeconds,
            durationSeconds: trackDuration ?? meta?.resources.first?.durationSeconds.flatMap { $0 > 0 ? $0 : nil },
            origin: .upnp(owner: .foreign(host: uri.flatMap { URL(string: $0)?.host })), commands: [])
    }
}
