// PushLedger.swift: which stream on the amp's renderer this app started ("own"), and the token that proves it.
//
// Purpose: `OwnSession` is what `RendererTransport.stop` takes, so a Stop compiles only for a stream the ledger
//   recorded. The play guard records the URI at SetAVTransportURI (not at Play: a renderer that starts on
//   SetAVTransportURI is already playing, and every refusal after that point must be able to stop it), with a borrowed
//   `PlayPermit`, so only the guard can record. The last own URI is persisted (`SettingsStore.lastOwnStreamURI`) so a
//   relaunch still knows its own stream.
// Context: cleared by an own Stop, a different URI on the renderer, and an empty renderer (`NO_MEDIA_PRESENT`). Stated
//   limit: a radio station URL is the same for every control point, so another app (or this app on another device)
//   playing the same station reads as own; the effect is that a Stop is allowed on it. `OwnSession` has a private
//   stored property with no default and a fileprivate initializer: another file can neither construct one nor add an
//   initializer that assigns the URI (scripts/streamer-gates.sh G-ID rows own-session-init and token-extension).
// Dependencies: PlayGuard (PlayPermit).
import Foundation

/// Proof that the app started the stream with this URI.
struct OwnSession: Sendable, Equatable {
    private let uri: String

    fileprivate init(uri: String) { self.uri = uri }

    var streamURI: String { uri }
}

actor PushLedger {
    private var ownURI: String?
    private let persist: @Sendable (String?) async -> Void

    init(lastOwnURI: String?, persist: @escaping @Sendable (String?) async -> Void = { _ in }) {
        ownURI = lastOwnURI
        self.persist = persist
    }

    /// Called by the guard just before its SetAVTransportURI, with the permit that write then consumes.
    func record(_ uri: String, permit: borrowing PlayPermit) async {
        ownURI = uri
        await persist(uri)
    }

    /// The own session when the renderer's current URI is the one recorded; nil for any other stream.
    func ownSession(for currentURI: String?) -> OwnSession? {
        guard let currentURI, !currentURI.isEmpty, currentURI == ownURI else { return nil }
        return OwnSession(uri: currentURI)
    }

    /// The renderer reports `currentURI` (nil: no media): a different stream or none ends the own session.
    func observe(currentURI: String?) async {
        guard ownURI != nil, currentURI != ownURI else { return }
        await clear()
    }

    func clear() async {
        ownURI = nil
        await persist(nil)
    }
}
