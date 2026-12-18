// InputSettings.swift: per-input user settings (rename, enable/disable, playback choice) and the merged catalog.
//
// Purpose: the amp knows inputs only as numbers; the model table gives default names; the user renames, hides
//   and chooses each one's playback (automatic, none or a target). `InputCatalog` merges the three into what
//   views and intents show.
// Context: pure functions over value types so they are trivially testable. An input with no stored setting is
//   enabled, carries its default name and the automatic choice; `.automatic` resolves in `AmpController` (it needs the
//   amp's host) through the model's `StreamerSpec`, so `InputItem.playbackTarget` is the explicit target only.
// Storage contract: the choice is stored under `playback`. Builds before the playback choice decode the key
//   `playbackTarget` and empty the whole input list on a target they cannot read, so `playbackTarget` is still
//   written, only for `PlaybackTarget.Kind.legacyStorable`: these are the kinds builds before the playback choice
//   decode under `playbackTarget`; the set is frozen, a new kind is never added to it, or an older build loses the
//   whole input list. An older build shows `None` and any later kind as "no target", and an edit there writes the
//   list back without `playback` (those inputs return as Automatic).
// Dependencies: HegelProtocol (AmpModel), PlaybackTarget.
import Foundation
import HegelProtocol

/// Where an input's playback comes from: the model's default, nothing, or an explicit target.
public enum PlaybackChoice: Hashable, Sendable, Codable {
    case automatic, noTarget
    case target(PlaybackTarget)

    private enum CodingKeys: String, CodingKey { case choice, target }

    /// `{"choice":"automatic"}`, `{"choice":"none"}` or `{"choice":"target","target":...}`; any other string throws.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .choice) {
        case "automatic": self = .automatic
        case "none": self = .noTarget
        case "target": self = .target(try c.decode(PlaybackTarget.self, forKey: .target))
        default:
            throw DecodingError.dataCorruptedError(forKey: .choice, in: c, debugDescription: "unknown playback choice")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .automatic: try c.encode("automatic", forKey: .choice)
        case .noTarget: try c.encode("none", forKey: .choice)
        case .target(let t):
            try c.encode("target", forKey: .choice)
            try c.encode(t, forKey: .target)
        }
    }

    /// The target that drives the row: `automatic` is what the model declares (the argument), `noTarget` is nil.
    public func resolved(automatic: PlaybackTarget?) -> PlaybackTarget? {
        switch self {
        case .automatic: automatic
        case .noTarget: nil
        case .target(let t): t
        }
    }

    /// Short text for the input list; nil when the choice says nothing worth showing.
    public var caption: String? {
        switch self {
        case .automatic: nil
        case .noTarget: "No playback"
        case .target(let t): t.caption
        }
    }
}

extension PlaybackTarget.Kind {
    /// Kinds that older builds decode under `playbackTarget`. Frozen: see the file header.
    static let legacyStorable: Set<PlaybackTarget.Kind> = [.plexamp, .macMediaKeys]
}

/// What the user changed about one input. Stored as a list in SettingsStore.
public struct InputSetting: Hashable, Sendable, Codable, Identifiable {
    public var number: Int
    /// User name; nil or empty keeps the model's default.
    public var name: String?
    public var isEnabled: Bool
    public var playback: PlaybackChoice

    public var id: Int { number }

    public init(number: Int, name: String? = nil, isEnabled: Bool = true, playback: PlaybackChoice = .automatic) {
        self.number = number
        self.name = name
        self.isEnabled = isEnabled
        self.playback = playback
    }

    private enum CodingKeys: String, CodingKey { case number, name, isEnabled, playback, playbackTarget }

    /// An unreadable choice degrades to `.automatic` and keeps the input; a record from before the choice carries
    /// only `playbackTarget`, which becomes `.target`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        number = try c.decode(Int.self, forKey: .number)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        if let choice = try? c.decodeIfPresent(PlaybackChoice.self, forKey: .playback) {
            playback = choice
        } else if let legacy = try? c.decodeIfPresent(PlaybackTarget.self, forKey: .playbackTarget) {
            playback = .target(legacy)
        } else {
            playback = .automatic
        }
    }

    /// Writes `playback`, and `playbackTarget` too for a legacy-storable target: that key is what builds before the
    /// playback choice read.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(number, forKey: .number)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(playback, forKey: .playback)
        if case .target(let t) = playback, PlaybackTarget.Kind.legacyStorable.contains(t.kind) {
            try c.encode(t, forKey: .playbackTarget)
        }
    }
}

/// The input editor's playback fields as a value, so the mapping to a `PlaybackChoice` is tested.
public struct PlaybackChoiceForm: Hashable, Sendable {
    public static let automaticTag = "automatic", noTargetTag = "none"
    /// `automaticTag`, `noTargetTag` or a `PlaybackTarget.Kind` raw value.
    public var tag: String
    public var host: String
    public var port: String
    /// Amp streamer fields; "" for every other choice.
    public var descriptionURL: String
    public var airPlayInfoURL: String

    public init(_ choice: PlaybackChoice) {
        let defaultPort = String(PlexampDriver.defaultPort)
        (descriptionURL, airPlayInfoURL) = ("", "")
        switch choice {
        case .automatic: (tag, host, port) = (Self.automaticTag, "", defaultPort)
        case .noTarget: (tag, host, port) = (Self.noTargetTag, "", defaultPort)
        case .target(.plexamp(let h, let p)): (tag, host, port) = (PlaybackTarget.Kind.plexamp.rawValue, h, String(p))
        case .target(.macMediaKeys): (tag, host, port) = (PlaybackTarget.Kind.macMediaKeys.rawValue, "", defaultPort)
        case .target(.ampStreamer(let d, let i)):
            (tag, host, port) = (PlaybackTarget.Kind.ampStreamer.rawValue, "", defaultPort)
            (descriptionURL, airPlayInfoURL) = (d, i ?? "")
        }
    }

    /// The typed URL as stored: http only (any case, saved lower-case), with a host and no user or password (UPnP
    /// needs none, and they would sit in UserDefaults in plain text). nil for anything else. Also the media-server URL
    /// rule (`MediaServers`).
    static func httpURL(_ s: String) -> String? {
        guard var c = URLComponents(string: s), c.scheme?.lowercased() == "http", let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil else { return nil }
        c.scheme = "http"
        return c.string
    }

    /// A Plexamp form with no host is `.noTarget`, as it was before the choice existed.
    public var choice: PlaybackChoice {
        switch tag {
        case Self.automaticTag: return .automatic
        case Self.noTargetTag: return .noTarget
        case PlaybackTarget.Kind.plexamp.rawValue:
            let h = host.trimmingCharacters(in: .whitespaces)
            guard !h.isEmpty else { return .noTarget }
            return .target(.plexamp(host: h, port: Int(port) ?? PlexampDriver.defaultPort))
        case PlaybackTarget.Kind.macMediaKeys.rawValue: return .target(.macMediaKeys)
        case PlaybackTarget.Kind.ampStreamer.rawValue:
            guard let d = Self.httpURL(descriptionURL.trimmingCharacters(in: .whitespaces)) else { return .noTarget }
            let i = Self.httpURL(airPlayInfoURL.trimmingCharacters(in: .whitespaces))
            return .target(.ampStreamer(descriptionURL: d, airPlayInfoURL: i))
        default: return .automatic
        }
    }
}

/// One input as the UI sees it: resolved name, enabled flag, the stored playback choice and the target it resolves to.
public struct InputItem: Hashable, Sendable, Identifiable {
    public var number: Int
    public var name: String
    public var defaultName: String
    public var isEnabled: Bool
    /// The stored choice.
    public var playback: PlaybackChoice
    /// The explicit target only; `.automatic` is nil here, because it needs the amp's host:
    /// `AmpController.playbackTarget` is the resolved one.
    public var playbackTarget: PlaybackTarget?

    public var id: Int { number }
    public var isRenamed: Bool { name != defaultName }
}

public enum InputCatalog {
    /// Every input of the model, in number order, with user settings applied. Inputs the model table does not
    /// list (e.g. Röst) fall back to "Input n" so a settings entry can still address them.
    public static func items(model: AmpModel, settings: [InputSetting]) -> [InputItem] {
        let byNumber = Dictionary(settings.map { ($0.number, $0) }, uniquingKeysWith: { _, last in last })
        let numbers = model.inputs.isEmpty ? Array(1...12) : model.inputs.map(\.number)
        return numbers.map { n in
            let defaultName = model.inputName(n) ?? "Input \(n)"
            let s = byNumber[n]
            let custom = s?.name?.trimmingCharacters(in: .whitespaces)
            let choice = s?.playback ?? .automatic
            return InputItem(
                number: n,
                name: (custom?.isEmpty == false) ? custom! : defaultName,
                defaultName: defaultName,
                isEnabled: s?.isEnabled ?? true,
                playback: choice,
                playbackTarget: choice.resolved(automatic: nil))
        }
    }

    public static func enabledItems(model: AmpModel, settings: [InputSetting]) -> [InputItem] {
        items(model: model, settings: settings).filter(\.isEnabled)
    }

    public static func item(number: Int, model: AmpModel, settings: [InputSetting]) -> InputItem? {
        items(model: model, settings: settings).first { $0.number == number }
    }

    /// Finds an input by what the user calls it (case- and whitespace-insensitive), then by its default name,
    /// then by "input N" / a bare number. Used by Siri ("switch to Pontus").
    public static func match(name query: String, model: AmpModel, settings: [InputSetting]) -> InputItem? {
        let q = normalize(query)
        guard !q.isEmpty else { return nil }
        let all = items(model: model, settings: settings)
        if let hit = all.first(where: { normalize($0.name) == q }) { return hit }
        if let hit = all.first(where: { normalize($0.defaultName) == q }) { return hit }
        let digits = q.replacingOccurrences(of: "input", with: "").trimmingCharacters(in: .whitespaces)
        if let n = Int(digits) { return all.first { $0.number == n } }
        // Last resort: a unique prefix match on the user name ("pont" -> "Pontus").
        let prefixed = all.filter { normalize($0.name).hasPrefix(q) }
        return prefixed.count == 1 ? prefixed[0] : nil
    }

    public static func normalize(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// Returns `settings` with `change` applied to one input (replacing any earlier entry for that number).
    public static func updating(_ settings: [InputSetting], with change: InputSetting) -> [InputSetting] {
        var out = settings.filter { $0.number != change.number }
        out.append(change)
        return out.sorted { $0.number < $1.number }
    }

    /// The next enabled input after `current`, wrapping around; nil when none is enabled.
    public static func next(after current: Int?, model: AmpModel, settings: [InputSetting]) -> InputItem? {
        let enabled = enabledItems(model: model, settings: settings)
        guard !enabled.isEmpty else { return nil }
        guard let current, let i = enabled.firstIndex(where: { $0.number == current }) else { return enabled[0] }
        return enabled[(i + 1) % enabled.count]
    }
}
