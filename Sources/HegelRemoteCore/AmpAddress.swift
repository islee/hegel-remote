// AmpAddress.swift: where the remembered amplifier is, and how the user named it.
//
// Purpose: the one value the app persists to find the amp again (manual entry or a discovery result), persisted as one
//   dictionary value (`storedDictionary`), also the form of the development launch argument.
// Context: `modelID` indexes `AmpModel.all`; the H590 is the default for the controls when the model is unknown,
//   because it is the only model with a live-verified input table. `modelSource` records whether the id was
//   detected, chosen or assumed; only the first two may carry a streamer play policy. Pure Foundation.
// Dependencies: HegelProtocol (AmpModel).
import Foundation
import HegelProtocol

/// Where a saved amp's model id came from. Only `.detected` and `.userChosen` may carry a streamer play policy (C7, #51).
public enum ModelSource: String, Sendable, Codable, CaseIterable {
    /// Matched from the amp's Bonjour name by discovery.
    case detected
    /// Picked by the user in Setup or Settings.
    case userChosen
    /// Nobody said: the H590 default for the controls, never for streamer policy.
    case assumed
}

public struct AmpAddress: Hashable, Sendable, Codable {
    public var host: String
    public var port: UInt16
    public private(set) var modelID: String
    public private(set) var modelSource: ModelSource
    /// Optional user label ("Living room"); nil shows just the model.
    public var name: String?

    public static let defaultPort: UInt16 = 50001

    public init(host: String, port: UInt16 = AmpAddress.defaultPort, modelID: String = AmpModel.h590.id,
                modelSource: ModelSource = .assumed, name: String? = nil) {
        self.host = host
        self.port = port
        self.modelID = modelID
        self.modelSource = modelSource
        self.name = name
    }

    public init(host: String, port: UInt16, detected model: AmpModel?) {
        self.host = host
        self.port = port
        self.modelID = model?.id ?? AmpModel.h590.id
        self.modelSource = model == nil ? .assumed : .detected
        self.name = nil
    }

    public mutating func setModel(_ id: String, source: ModelSource) {
        modelID = id
        modelSource = source
    }

    /// Reads the stored value, or the `-ampAddress` launch argument (an old-style plist dictionary, so every value may be
    /// a string). Nil for a missing or empty host, or a port that is present but not 1-65535. An absent port is the
    /// standard one; an absent model id is the H590 and assumed; an absent or unknown source is assumed (#68).
    public init?(storedDictionary d: [String: Any]) {
        guard let host = (d["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { return nil }
        let port: Int
        if let raw = d["port"] {
            guard let value = (raw as? Int) ?? (raw as? String).flatMap({ Int($0) }), (1...65535).contains(value) else { return nil }
            port = value
        } else {
            port = Int(Self.defaultPort)
        }
        self.host = host
        self.port = UInt16(port)
        if let id = d["modelID"] as? String, !id.isEmpty {
            modelID = id
            modelSource = (d["modelSource"] as? String).flatMap(ModelSource.init(rawValue:)) ?? .assumed
        } else {
            modelID = AmpModel.h590.id
            modelSource = .assumed
        }
        name = (d["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The one stored value (`SettingsStore` key `ampAddress`): host, port (`Int(port)`), modelID, modelSource, and name when set.
    public var storedDictionary: [String: Any] {
        var d: [String: Any] = ["host": host, "port": Int(port), "modelID": modelID, "modelSource": modelSource.rawValue]
        if let name { d["name"] = name }
        return d
    }

    public var model: AmpModel { AmpModel.model(id: modelID) ?? .h590 }

    /// "H590" or "H590 · Living room".
    public var title: String {
        if let name, !name.isEmpty { return "\(model.displayName) · \(name)" }
        return model.displayName
    }

    /// Parses what a user types in the manual field: `192.168.1.20`, `192.168.1.20:50002` or `amp.local`.
    /// Returns nil for an empty host or a bad port.
    public static func parse(_ text: String) -> AmpAddress? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // An IPv6 literal would contain several colons; only one colon means host:port.
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard let port = UInt16(parts[1]), port > 0, !parts[0].isEmpty else { return nil }
            return AmpAddress(host: String(parts[0]), port: port)
        }
        guard parts.count == 1 else { return nil }
        return AmpAddress(host: trimmed)
    }

    /// Host, with the port appended only when it is not the standard one.
    public var displayHost: String { port == Self.defaultPort ? host : "\(host):\(port)" }
}
