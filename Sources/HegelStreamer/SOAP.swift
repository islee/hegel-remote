// SOAP.swift: UPnP SOAP envelope encode/decode and the small XML tree the other parsers share.
//
// Purpose: build a request envelope, read a response or fault, and give DeviceDescription and DIDLLite one
//   local-name XML tree (renderers differ in prefixes and sometimes omit namespace declarations).
// Context: XMLParser with namespace processing off; external entities are never resolved. Entities decode once, in the
//   parser, so escaped DIDL inside a SOAP value arrives as the DIDL text. Faults arrive as HTTP 500 with a body.
// Dependencies: Foundation (FoundationXML on Linux).
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public struct SOAPFault: Error, Equatable, Sendable {
    public let faultCode: String
    public let faultString: String
    public let upnpErrorCode: Int?
    public let upnpErrorDescription: String?
}

public enum SOAP {
    /// `urn:<domain>:service:<name>:<version>`, ASCII only; anything else never reaches an envelope or a header.
    static func isValidServiceType(_ s: String) -> Bool {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "urn", parts[2] == "service" else { return false }
        func all(_ p: Substring, _ allowed: (Unicode.Scalar) -> Bool) -> Bool { !p.isEmpty && p.unicodeScalars.allSatisfy(allowed) }
        func alnum(_ c: Unicode.Scalar) -> Bool { ("A"..."Z").contains(c) || ("a"..."z").contains(c) || ("0"..."9").contains(c) }
        return all(parts[1]) { alnum($0) || $0 == "." || $0 == "-" } && all(parts[3]) { alnum($0) || $0 == "_" || $0 == "." || $0 == "-" }
            && all(parts[4]) { ("0"..."9").contains($0) }
    }

    /// `^[A-Za-z][A-Za-z0-9_]*$`: an XML element name that cannot carry markup.
    static func isValidName(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, ("A"..."Z").contains(first) || ("a"..."z").contains(first) else { return false }
        return s.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
    }

    package static func envelope(serviceType: String, action: String, arguments: [(String, String)]) throws -> Data {
        guard isValidServiceType(serviceType) else { throw StreamerError.malformed("service type") }
        guard isValidName(action), arguments.allSatisfy({ isValidName($0.0) }) else { throw StreamerError.malformed("action or argument name") }
        let args = arguments.map { "<\($0.0)>\(escape($0.1))</\($0.0)>" }.joined()
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
            + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
            + "<s:Body><u:\(action) xmlns:u=\"\(serviceType)\">\(args)</u:\(action)></s:Body></s:Envelope>"
        return Data(xml.utf8)
    }

    static func escape(_ s: String) -> String {
        var out = ""
        for c in s {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(c)
            }
        }
        return out
    }

    /// The children of `<action>Response` as name to text; a Fault body throws `.soapFault`.
    static func parseResponse(_ data: Data, action: String) throws -> [String: String] {
        guard let root = XMLNode.parse(data) else { throw StreamerError.malformed("SOAP response is not XML") }
        if let response = root.firstDescendant("\(action)Response") {
            return Dictionary(response.children.map { ($0.name, $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }, uniquingKeysWith: { first, _ in first })
        }
        if let fault = fault(in: root) { throw StreamerError.soapFault(fault) }
        throw StreamerError.malformed("no \(action)Response element")
    }

    static func parseFault(_ data: Data) -> SOAPFault? {
        XMLNode.parse(data).flatMap(fault(in:))
    }

    private static func fault(in root: XMLNode) -> SOAPFault? {
        guard let node = root.firstDescendant("Fault") else { return nil }
        let code = node.firstDescendant("errorCode")?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SOAPFault(
            faultCode: node.child("faultcode")?.text ?? "",
            faultString: node.child("faultstring")?.text ?? "",
            upnpErrorCode: code.flatMap { Int($0) },
            upnpErrorDescription: node.firstDescendant("errorDescription")?.text)
    }
}

/// A parsed element, matched by local name (the part after the last colon).
final class XMLNode {
    let name: String
    let attributes: [String: String]
    var text = ""
    var children: [XMLNode] = []

    init(qualifiedName: String, attributes: [String: String]) {
        name = qualifiedName.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) ?? qualifiedName
        self.attributes = attributes
    }

    func child(_ local: String) -> XMLNode? { children.first { $0.name == local } }

    func childText(_ local: String) -> String? { child(local)?.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    func firstDescendant(_ local: String) -> XMLNode? {
        for c in children {
            if c.name == local { return c }
            if let found = c.firstDescendant(local) { return found }
        }
        return nil
    }

    func descendants(_ local: String) -> [XMLNode] {
        children.flatMap { ($0.name == local ? [$0] : []) + $0.descendants(local) }
    }

    /// Deepest element nesting accepted; real UPnP and DIDL-Lite documents stay under 10 levels. A deeper document is
    /// rejected so a hostile device cannot exhaust the stack in the recursive walks below.
    static let maxDepth = 64

    /// The root element, or nil when the data is not well-formed XML or nests deeper than `maxDepth`.
    static func parse(_ data: Data) -> XMLNode? {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        let builder = TreeBuilder()
        parser.delegate = builder
        guard parser.parse(), !builder.tooDeep else { return nil }
        return builder.root
    }
}

private final class TreeBuilder: NSObject, XMLParserDelegate {
    var root: XMLNode?
    var tooDeep = false
    private var stack: [XMLNode] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        guard stack.count < XMLNode.maxDepth else {
            tooDeep = true
            parser.abortParsing()
            return
        }
        let node = XMLNode(qualifiedName: elementName, attributes: attributeDict)
        stack.last?.children.append(node)
        if root == nil { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        stack.last?.text += String(decoding: CDATABlock, as: UTF8.self)
    }
}
