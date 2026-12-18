// EgressPolicy.swift: the runtime check both read senders run before any byte of a request leaves the process.
//
// Purpose: no request that names a UPnP action leaves through a read sender unless it is a read the readers themselves
//   compose. A request with a SOAPACTION header (any case, any prefix such as `01-`) passes only as a POST whose header
//   names a `ReadAction` and whose body is byte-equal to `SOAP.envelope` re-composed from the header and the body's
//   arguments: the very function `SOAPClient` sends, so there is no second implementation to drift. Every request's
//   method must be an RFC 7230 token (a CR/LF in the method reaches the wire and injects headers; Foundation drops a
//   header whose value holds one). A request with no SOAPACTION header is refused when its body holds the token
//   `soapaction` in any case (a request line smuggled inside a body), and when its body is a stream (a stream cannot be
//   scanned); no caller sets a stream.
// Context: an allowlist that fails closed (write-guard-study, design G). The H590 runs the action named in the body,
//   not the header (read-only probe, 2026-12-18), so a header-only check is void, and "parse, then refuse writes" would
//   fail open on any difference between this parser and the renderer's; byte equality removes the difference. A
//   request with no SOAPACTION header is inspected only for that token: the H590 answers such a POST with 400
//   (measured on the H590 only; each new model needs its own probe before its streamer row). The H590 gates on the
//   presence of that header line and a header name is one contiguous ASCII token, so the byte scan is complete against
//   what the amp parses; an argument value or a webhook body that holds the word is a false refusal by design. The writer (WS4) owns its own session.
//   An argument value holding CR is refused (the parser turns line ends into LF), a false refusal by design.
// Dependencies: Foundation (FoundationNetworking on Linux), SOAP (envelope, validators, XMLNode), ReadAction.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Why a read sender refused a request before sending it; `rule` names the policy rule.
public enum EgressRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    case methodNotToken, soapActionForm, notARead, bodyNotCanonical, soapActionSmuggled

    public var rule: String {
        switch self {
        case .methodNotToken: "method-token"
        case .soapActionForm: "soapaction-form"
        case .notARead: "soapaction-read"
        case .bodyNotCanonical: "soap-body-canonical"
        case .soapActionSmuggled: "soapaction-smuggled"
        }
    }

    public var description: String { "Refused by the egress policy (\(rule))." }
}

public enum EgressPolicy {
    /// Throws an `EgressRefusal` unless a read sender may send `request` (see the file header).
    public static func check(_ request: URLRequest) throws {
        try checkMethod(request.httpMethod ?? "GET")
        let soap = (request.allHTTPHeaderFields ?? [:]).filter { $0.key.lowercased().contains("soapaction") }
        guard let header = soap.first else {
            guard request.httpBodyStream == nil, !holdsSoapActionToken(request.httpBody) else { throw EgressRefusal.soapActionSmuggled }
            return
        }
        guard soap.count == 1, request.httpMethod == "POST", request.httpBodyStream == nil, let body = request.httpBody,
              let named = parseSOAPAction(header.value) else { throw EgressRefusal.soapActionForm }
        guard let action = ReadAction(rawValue: named.action) else { throw EgressRefusal.notARead }
        guard let calls = XMLNode.parse(body)?.child("Body")?.children, calls.count == 1 else { throw EgressRefusal.bodyNotCanonical }
        let arguments = calls[0].children.map { ($0.name, $0.text) }
        // CRITICAL: byte equality with the readers' own SOAP.envelope decides; never replace it with a parse-and-refuse.
        guard let canonical = try? SOAP.envelope(serviceType: named.serviceType, action: action.rawValue, arguments: arguments),
              canonical == body else { throw EgressRefusal.bodyNotCanonical }
    }

    /// RFC 7230 `token` (1*tchar): no space, CR, LF or separator can reach the request line.
    public static func checkMethod(_ method: String) throws {
        guard !method.isEmpty, method.unicodeScalars.allSatisfy(tchar.contains) else { throw EgressRefusal.methodNotToken }
    }

    /// True when `body` holds the ASCII bytes `soapaction` in any case.
    static func holdsSoapActionToken(_ body: Data?) -> Bool {
        guard let body else { return false }
        let lowered = Data(body.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 })
        return lowered.range(of: Data("soapaction".utf8)) != nil
    }

    static let tchar = Set("!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".unicodeScalars)

    /// `"<serviceType>#<action>"` with both quotes, a valid service type and a valid element name; nil otherwise.
    static func parseSOAPAction(_ value: String) -> (serviceType: String, action: String)? {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return nil }
        let inner = value.dropFirst().dropLast()
        guard let hash = inner.lastIndex(of: "#") else { return nil }
        let serviceType = String(inner[..<hash]), action = String(inner[inner.index(after: hash)...])
        guard SOAP.isValidServiceType(serviceType), SOAP.isValidName(action) else { return nil }
        return (serviceType, action)
    }
}
