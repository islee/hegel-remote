// StreamerHTTP.swift: the HTTP seam, error type and the closed set of read-only UPnP actions.
//
// Purpose: everything HegelStreamer sends goes through `SOAPClient.call`, which accepts only a `ReadAction`; the type
//   has no case that writes, so no caller can send a UPnP write (checked again by scripts/streamer-gates.sh).
// Context: UPnP faults arrive as HTTP 500 with a SOAP body. Adding a case here means adding a read (Get* or Browse);
//   the gate fails on any other raw value and on several cases per line.
// Dependencies: Foundation (FoundationNetworking on Linux).
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public protocol StreamerHTTP: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionStreamerHTTP: StreamerHTTP {
    let session: URLSession

    public init(timeout: TimeInterval = 5) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    public func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw StreamerError.malformed("not an HTTP response") }
        return (data, http)
    }
}

public enum StreamerError: Error, Equatable, Sendable {
    case httpStatus(Int)
    case soapFault(SOAPFault)
    case notADevice
    case missingService(String)
    case malformed(String)
}

enum ReadAction: String, Sendable {
    case getTransportInfo = "GetTransportInfo"
    case getMediaInfo = "GetMediaInfo"
    case getPositionInfo = "GetPositionInfo"
    case getCurrentTransportActions = "GetCurrentTransportActions"
    case getVolume = "GetVolume"
    case getMute = "GetMute"
    case getProtocolInfo = "GetProtocolInfo"
}

extension ReadAction {
    var serviceKind: String {
        switch self {
        case .getTransportInfo, .getMediaInfo, .getPositionInfo, .getCurrentTransportActions: "AVTransport"
        case .getVolume, .getMute: "RenderingControl"
        case .getProtocolInfo: "ConnectionManager"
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
        request.httpBody = SOAP.envelope(serviceType: service.serviceType, action: action.rawValue, arguments: arguments)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service.serviceType)#\(action.rawValue)\"", forHTTPHeaderField: "SOAPACTION")
        let (body, response) = try await http.perform(request)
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
