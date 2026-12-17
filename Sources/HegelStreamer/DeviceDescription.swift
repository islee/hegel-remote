// DeviceDescription.swift: UPnP device description (description.xml) parsing.
//
// Purpose: find each service's absolute control URL, whichever of the root or an embedded device hosts it.
// Context: relative URLs resolve against `URLBase` when present, else the URL the description was fetched from.
//   Service types are matched by `urn:schemas-upnp-org:service:<Name>:` prefix so any version is accepted, and only
//   when well formed (SOAP.isValidServiceType). A service whose control or event URL is not http on the host and port
//   the description was fetched from (URLBase included) is dropped, so a description cannot aim a request elsewhere.
// Dependencies: Foundation, SOAP.swift (XMLNode), StreamerHTTP.swift.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ServiceEndpoint: Sendable, Equatable {
    public let serviceType: String
    public let serviceId: String
    public let controlURL: URL
    public let eventSubURL: URL?
}

public struct DeviceDescription: Sendable, Equatable {
    public let deviceType: String
    public let friendlyName: String
    public let manufacturer: String?
    public let modelName: String?
    public let services: [ServiceEndpoint]

    public static func parse(_ data: Data, fetchedFrom: URL) throws -> DeviceDescription {
        guard let root = XMLNode.parse(data) else { throw StreamerError.notADevice }
        guard let device = root.name == "device" ? root : root.firstDescendant("device") else { throw StreamerError.notADevice }
        let base = root.childText("URLBase").flatMap { URL(string: $0) } ?? fetchedFrom
        func resolve(_ s: String?) -> URL? {
            guard let s, !s.isEmpty else { return nil }
            return URL(string: s, relativeTo: base)?.absoluteURL
        }
        func sameOrigin(_ url: URL) -> Bool {
            url.scheme?.lowercased() == "http" && url.host?.lowercased() == fetchedFrom.host?.lowercased()
                && (url.port ?? 80) == (fetchedFrom.port ?? 80)
        }
        let services = device.descendants("service").compactMap { node -> ServiceEndpoint? in
            guard let type = node.childText("serviceType"), SOAP.isValidServiceType(type),
                  let control = resolve(node.childText("controlURL")), sameOrigin(control) else { return nil }
            let event = resolve(node.childText("eventSubURL"))
            if let event, !sameOrigin(event) { return nil }
            return ServiceEndpoint(serviceType: type, serviceId: node.childText("serviceId") ?? "", controlURL: control, eventSubURL: event)
        }
        return DeviceDescription(
            deviceType: device.childText("deviceType") ?? "", friendlyName: device.childText("friendlyName") ?? "",
            manufacturer: device.childText("manufacturer"), modelName: device.childText("modelName"), services: services)
    }

    /// The trace sees the capped body before the status check, as SOAPClient does.
    static func fetch(_ url: URL, http: any StreamerHTTP, trace: (@Sendable (String, Data) -> Void)?) async throws -> DeviceDescription {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (rawBody, response) = try await http.perform(request)
        let body = try capped(rawBody)
        trace?("description", body)
        guard response.statusCode == 200 else { throw StreamerError.httpStatus(response.statusCode) }
        return try parse(body, fetchedFrom: url)
    }

    public func service(_ kind: String) -> ServiceEndpoint? {
        services.first { $0.serviceType.hasPrefix("urn:schemas-upnp-org:service:\(kind):") }
    }
}
