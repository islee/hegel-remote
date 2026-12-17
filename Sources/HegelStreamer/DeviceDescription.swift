// DeviceDescription.swift: UPnP device description (description.xml) parsing.
//
// Purpose: find each service's absolute control URL, whichever of the root or an embedded device hosts it.
// Context: relative URLs resolve against `URLBase` when present, else the URL the description was fetched from.
//   Service types are matched by `urn:schemas-upnp-org:service:<Name>:` prefix so any version is accepted.
// Dependencies: Foundation, SOAP.swift (XMLNode).
import Foundation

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
        let services = device.descendants("service").compactMap { node -> ServiceEndpoint? in
            guard let type = node.childText("serviceType"), let control = resolve(node.childText("controlURL")) else { return nil }
            return ServiceEndpoint(serviceType: type, serviceId: node.childText("serviceId") ?? "", controlURL: control,
                                   eventSubURL: resolve(node.childText("eventSubURL")))
        }
        return DeviceDescription(
            deviceType: device.childText("deviceType") ?? "", friendlyName: device.childText("friendlyName") ?? "",
            manufacturer: device.childText("manufacturer"), modelName: device.childText("modelName"), services: services)
    }

    public func service(_ kind: String) -> ServiceEndpoint? {
        services.first { $0.serviceType.hasPrefix("urn:schemas-upnp-org:service:\(kind):") }
    }
}
