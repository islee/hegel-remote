// RendererTransport.swift: the one sender of UPnP writes to the amp's renderer, used only by the play guard.
//
// Purpose: compose and send the five writes the app may make (`WriteAction`: SetAVTransportURI, Play, Pause, Stop,
//   SetVolume) and nothing else: no Seek, Next, Previous, SetMute or SetPlayMode. `setURI`, `play` and `setVolume` each
//   consume a `PlayPermit`, which only PlayGuard.swift can make, so no other code compiles one of those writes. `stop`
//   takes an `OwnSession` (only PushLedger.swift makes one) and also checks the renderer still holds that URI; `pause`
//   takes nothing (pausing any session is allowed).
// Context: the read senders (`URLSessionStreamerHTTP`, `URLSessionHTTPClient`) run `EgressPolicy`, which refuses every
//   write by design and is never loosened for this file; so this actor owns a private ephemeral session of its own,
//   refuses redirects, caps reply bodies at `maxBodyBytes`, and sends only to the control URL of the renderer whose
//   description it read, on that description's host and port. Envelopes come from `SOAP.envelope` (`package` access:
//   Core may call it, the apps and hegelctl cannot), which validates the service type and the names before this file
//   puts the service type in a header. Reads (description, transport state, volume, current URI) go through
//   `reader`, a `RendererReader` on a read sender. scripts/streamer-gates.sh allowlists this file for the session,
//   header and envelope identifiers and exempts exactly this path from the frozen app-side write-name denylist.
// Dependencies: Foundation, HegelStreamer (SOAP.envelope, RendererReader, StreamerHTTP, StreamerError, maxBodyBytes),
//   PlayGuard (PlayPermit), PushLedger (OwnSession).
import Foundation
import HegelStreamer

/// The closed set of renderer writes; each knows its service.
enum WriteAction: String, Sendable, CaseIterable {
    case setAVTransportURI = "SetAVTransportURI"
    case play = "Play"
    case pause = "Pause"
    case stop = "Stop"
    case setVolume = "SetVolume"

    var serviceKind: String { self == .setVolume ? "RenderingControl" : "AVTransport" }
}

/// Why the transport refused to send a write.
enum RendererWriteError: Error, Equatable, Sendable {
    /// The renderer holds another URI than the own session's: never stop a stream the app did not start.
    case notOwnSession
    /// The description's control URL points at another host or port than the description itself.
    case foreignControlURL
}

/// Answers every redirect with "do not follow" (the read senders' delegates are private to their files).
private final class WriterRefusesRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor RendererTransport {
    nonisolated let reader: RendererReader
    nonisolated let descriptionURL: URL
    private let session: URLSession

    /// `http` is the read sender `reader` uses; writes never go through it.
    init(descriptionURL: URL, http: any StreamerHTTP = URLSessionStreamerHTTP(), timeout: TimeInterval = 5) {
        self.descriptionURL = descriptionURL
        reader = RendererReader(descriptionURL: descriptionURL, http: http)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: WriterRefusesRedirects(), delegateQueue: nil)
    }

    func setURI(_ uri: String, metadata: String, permit: consuming PlayPermit) async throws {
        try await send(.setAVTransportURI, [("InstanceID", "0"), ("CurrentURI", uri), ("CurrentURIMetaData", metadata)])
    }

    func play(permit: consuming PlayPermit) async throws {
        try await send(.play, [("InstanceID", "0"), ("Speed", "1")])
    }

    func setVolume(_ volume: Int, permit: consuming PlayPermit) async throws {
        try await send(.setVolume, [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(volume))])
    }

    func pause() async throws {
        try await send(.pause, [("InstanceID", "0")])
    }

    /// Stops the renderer only while it still holds the own session's URI.
    func stop(_ own: OwnSession) async throws {
        guard try await reader.mediaInfo().currentURI == own.streamURI else { throw RendererWriteError.notOwnSession }
        try await send(.stop, [("InstanceID", "0")])
    }

    private func send(_ action: WriteAction, _ arguments: [(String, String)]) async throws {
        guard let service = try await reader.description().service(action.serviceKind) else {
            throw StreamerError.missingService(action.serviceKind)
        }
        guard service.controlURL.host() == descriptionURL.host(), service.controlURL.port == descriptionURL.port else {
            throw RendererWriteError.foreignControlURL
        }
        var request = URLRequest(url: service.controlURL)
        request.httpMethod = "POST"
        request.httpBody = try SOAP.envelope(serviceType: service.serviceType, action: action.rawValue, arguments: arguments)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service.serviceType)#\(action.rawValue)\"", forHTTPHeaderField: "SOAPACTION")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw StreamerError.malformed("not an HTTP response") }
        guard data.count <= maxBodyBytes else { throw StreamerError.bodyTooLarge }
        guard http.statusCode == 200 else { throw StreamerError.httpStatus(http.statusCode) }
    }
}
