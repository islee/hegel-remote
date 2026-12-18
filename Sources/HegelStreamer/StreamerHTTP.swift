// StreamerHTTP.swift: the HTTP seam, error type and the closed set of read-only UPnP actions.
//
// Purpose: `SOAPClient.call` is the only SOAP sender and accepts only a `ReadAction`, a type with no case that writes.
//   That closes SOAP calls only: the description and AirPlay GETs go through `StreamerHTTP` directly.
//   `URLSessionStreamerHTTP` runs `EgressPolicy.check` before sending, so no caller can send a UPnP write through it.
//   scripts/streamer-gates.sh is a backstop (raw values, a denylist of write names, the CLI's imports of HTTP types,
//   the G-ID identifier allowlist) and `EgressPolicy` is the runtime guard; code review is the rest.
// Context: UPnP faults arrive as HTTP 500 with a SOAP body. Adding a case here means adding a read (Get* or Browse);
//   the gate fails on a case without an explicit Get*/Browse raw value and on several cases per line. Responses are
//   capped at `maxBodyBytes` and redirects are refused: a device on the LAN is untrusted input.
// Dependencies: Foundation (FoundationNetworking on Linux).
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public protocol StreamerHTTP: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public let maxBodyBytes = 1 << 20

/// Returns the body, or throws `.bodyTooLarge` past `maxBodyBytes`; every consumer of a body calls it before parsing.
func capped(_ data: Data) throws -> Data {
    guard data.count <= maxBodyBytes else { throw StreamerError.bodyTooLarge }
    return data
}

/// Answers every HTTP redirect with "do not follow": the 3xx is returned and surfaces as `.httpStatus`.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct URLSessionStreamerHTTP: StreamerHTTP {
    private let session: URLSession

    public init(timeout: TimeInterval = 5) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    public func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try EgressPolicy.check(request)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw StreamerError.malformed("not an HTTP response") }
        return (try capped(data), http)
    }
}

public enum StreamerError: Error, Equatable, Sendable {
    case httpStatus(Int)
    case soapFault(SOAPFault)
    case notADevice
    case missingService(String)
    case malformed(String)
    case wrongDeviceType(String)
    case bodyTooLarge
}

enum ReadAction: String, Sendable, CaseIterable {
    case getTransportInfo = "GetTransportInfo"
    case getMediaInfo = "GetMediaInfo"
    case getPositionInfo = "GetPositionInfo"
    case getCurrentTransportActions = "GetCurrentTransportActions"
    case getVolume = "GetVolume"
    case getMute = "GetMute"
    case getProtocolInfo = "GetProtocolInfo"
    case browse = "Browse"
}

extension ReadAction {
    var serviceKind: String {
        switch self {
        case .getTransportInfo, .getMediaInfo, .getPositionInfo, .getCurrentTransportActions: "AVTransport"
        case .getVolume, .getMute: "RenderingControl"
        case .getProtocolInfo: "ConnectionManager"
        case .browse: "ContentDirectory"
        }
    }
}

struct SOAPClient {
    let http: any StreamerHTTP
    let trace: (@Sendable (String, Data) -> Void)?

    /// POSTs one read action to the service's control URL. The trace sees every body (any status) before parsing.
    func call(_ action: ReadAction, on service: ServiceEndpoint, arguments: [(String, String)]) async throws -> [String: String] {
        var request = URLRequest(url: service.controlURL)
        request.httpMethod = "POST"
        request.httpBody = try SOAP.envelope(serviceType: service.serviceType, action: action.rawValue, arguments: arguments)
        let soapAction = "\"\(service.serviceType)#\(action.rawValue)\""
        guard !soapAction.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else { throw StreamerError.malformed("header value") }
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue(soapAction, forHTTPHeaderField: "SOAPACTION")
        let (rawBody, response) = try await http.perform(request)
        let body = try capped(rawBody)
        trace?(action.rawValue, body)
        switch response.statusCode {
        case 200:
            return try SOAP.parseResponse(body, action: action.rawValue)
        case 500:
            if let fault = SOAP.parseFault(body) { throw StreamerError.soapFault(fault) }
            throw StreamerError.httpStatus(500)
        default:
            throw StreamerError.httpStatus(response.statusCode)
        }
    }
}
