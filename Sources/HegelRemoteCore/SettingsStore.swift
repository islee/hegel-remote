// SettingsStore.swift: everything the app persists, as one observable object over UserDefaults.
//
// Purpose: a single source of truth for the remembered amp, skin choice, control choice, input settings,
//   custom buttons, user skins and media servers (a JSON list, decoded per element; URLs re-validated on load).
//   Views bind to it; intents read it; tests give it an isolated suite.
// Context: free-account signing (no App Groups), so plain UserDefaults is enough: intents run inside the app
//   process. Scalars are stored under plain keys so launch arguments (`-lightSkinID silver`) override them, which
//   the screenshot script relies on; collections are JSON blobs.
//   Input settings decode per element, so one unreadable entry costs that entry, not the list.
//   The streamer play guard's state (volume ceiling, latch, last own stream) is one JSON blob read only when no
//   overriding domain (launch arguments, registration, global) holds its key: there, and for an unreadable blob, it
//   reads as latched with the ceiling at the model's minimum, so no launch argument can raise the ceiling or clear
//   the latch. The amp's model provenance is stored beside its id; an assumed model carries no streamer
//   play policy (`streamerPolicySpec`). The experimental streamer Play
//   switch is deliberately not persisted (it lives in `AmpController` memory, off at every launch). While an
//   overriding domain holds the guard state, the ceiling edit and the latch clear are refused (see
//   `streamerPlaySettingsEditable`).
// Dependencies: Foundation, HegelProtocol, the Core model types.
import Foundation
import HegelProtocol

@MainActor @Observable
public final class SettingsStore {
    public static let shared = SettingsStore()

    enum Key {
        static let ampHost = "ampHost", ampPort = "ampPort", ampModelID = "ampModelID", ampModelSource = "ampModelSource", ampName = "ampName"
        // `skinID` is the pre-pairing single-skin key; it is only read, once, to migrate.
        static let skinID = "skinID", volumeControl = "volumeControl"
        static let appearance = "appearance", lightSkinID = "lightSkinID", darkSkinID = "darkSkinID"
        // Set once the both-slots migration of build f7c36c7 has been repaired (see `loadPairing`).
        static let pairingRepaired = "pairingRepaired"
        static let iconChoice = "iconChoice", iconFollowsModel = "iconFollowsModel"
        static let inputSettings = "inputSettings", customButtons = "customButtons", userSkins = "userSkins"
        static let plexClientID = "plexClientID"
        static let mediaServers = "mediaServers"
        // One JSON blob, never plain scalars: a `-key value` launch argument must not raise the ceiling or clear the latch.
        static let streamerGuard = "streamerGuard"
    }

    private let defaults: UserDefaults

    public var ampAddress: AmpAddress? {
        didSet {
            defaults.set(ampAddress?.host, forKey: Key.ampHost)
            defaults.set(ampAddress.map { Int($0.port) }, forKey: Key.ampPort)
            defaults.set(ampAddress?.modelID, forKey: Key.ampModelID)
            defaults.set(ampAddress?.modelSource.rawValue, forKey: Key.ampModelSource)
            defaults.set(ampAddress?.name, forKey: Key.ampName)
        }
    }

    public var appearance: AppearanceSetting {
        didSet { defaults.set(appearance.rawValue, forKey: Key.appearance) }
    }

    public var skinPairing: SkinPairing {
        didSet {
            defaults.set(skinPairing.lightID, forKey: Key.lightSkinID)
            defaults.set(skinPairing.darkID, forKey: Key.darkSkinID)
        }
    }

    /// The current system scheme, pushed in by the apps from the SwiftUI `colorScheme`. Not persisted.
    public var systemIsDark = false

    public var iconChoice: IconChoice {
        didSet { defaults.set(iconChoice.storageValue, forKey: Key.iconChoice) }
    }

    /// The app icon follows the amp model (Settings > Model or discovery) when that model has an icon; the stored
    /// `iconChoice` applies only when this is off. Default on (owner, 2026-11-16: "selecting model … should change icon").
    public var iconFollowsModel: Bool {
        didSet { defaults.set(iconFollowsModel, forKey: Key.iconFollowsModel) }
    }

    /// nil = use the skin's own default.
    public var volumeControlOverride: VolumeControlKind? {
        didSet { defaults.set(volumeControlOverride?.rawValue, forKey: Key.volumeControl) }
    }

    public var inputSettings: [InputSetting] {
        didSet { store(inputSettings, key: Key.inputSettings) }
    }

    public var customButtons: [CustomButton] {
        didSet { store(customButtons, key: Key.customButtons) }
    }

    public var userSkins: [Skin] {
        didSet { store(userSkins, key: Key.userSkins) }
    }

    public var mediaServers: [SavedMediaServer] {
        didSet { store(mediaServers, key: Key.mediaServers) }
    }

    /// Stable Plex Companion client identifier for this install.
    public let plexClientID: String

    /// The play guard's persisted state (`StreamerGuardSettings`); the experimental Play switch is not here (C6).
    private var streamerGuard: StreamerGuardSettings {
        didSet { store(streamerGuard, key: Key.streamerGuard) }
    }

    private let streamerGuardOverridden: Bool

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let host = defaults.string(forKey: Key.ampHost), !host.isEmpty {
            let port = defaults.integer(forKey: Key.ampPort)
            ampAddress = AmpAddress(
                host: host,
                port: (1...65535).contains(port) ? UInt16(port) : AmpAddress.defaultPort,
                modelID: defaults.string(forKey: Key.ampModelID) ?? AmpModel.h590.id,
                modelSource: Self.ampAddressIsOverridden(defaults)
                    ? .assumed
                    : defaults.string(forKey: Key.ampModelSource).flatMap(ModelSource.init(rawValue:)) ?? .assumed,
                name: defaults.string(forKey: Key.ampName))
        } else {
            ampAddress = nil
        }
        appearance = defaults.string(forKey: Key.appearance).flatMap(AppearanceSetting.init(rawValue:)) ?? .system
        skinPairing = Self.loadPairing(from: defaults)
        iconChoice = IconChoice(storageValue: defaults.string(forKey: Key.iconChoice))
        iconFollowsModel = defaults.object(forKey: Key.iconFollowsModel) as? Bool ?? true
        volumeControlOverride = defaults.string(forKey: Key.volumeControl).flatMap(VolumeControlKind.init(rawValue:))
        inputSettings = Self.load([LossyElement<InputSetting>].self, key: Key.inputSettings, from: defaults)?.compactMap(\.value) ?? []
        // First launch ships one example preset; an emptied list stays empty (the key then holds `[]`).
        customButtons = Self.load([CustomButton].self, key: Key.customButtons, from: defaults) ?? [.exampleLateNight]
        userSkins = Self.load([Skin].self, key: Key.userSkins, from: defaults) ?? []
        mediaServers = Self.load([LossyElement<SavedMediaServer>].self, key: Key.mediaServers, from: defaults)?
            .compactMap(\.value).filter { PlaybackChoiceForm.httpURL($0.descriptionURL) == $0.descriptionURL } ?? []
        streamerGuardOverridden = Self.streamerGuardIsOverridden(defaults)
        streamerGuard = Self.loadStreamerGuard(from: defaults)
        if let id = defaults.string(forKey: Key.plexClientID) {
            plexClientID = id
        } else {
            plexClientID = "hegel-remote-" + UUID().uuidString.lowercased()
            defaults.set(plexClientID, forKey: Key.plexClientID)
        }
    }

    // MARK: Derived

    public var allSkins: [Skin] { Skin.builtIns + userSkins }

    /// The skin to draw now: appearance setting + system scheme + pairing.
    public var skin: Skin {
        SkinResolver.resolve(appearance: appearance, systemIsDark: systemIsDark, pairing: skinPairing, skins: allSkins)
    }

    /// The icon to apply: the model's icon while `iconFollowsModel` is on (the default icon for a model without
    /// artwork), otherwise the stored choice, or the default when its artwork does not exist.
    public var effectiveIconChoice: IconChoice {
        iconFollowsModel ? AppIcons.icon(forModelID: model.id) : AppIcons.effective(iconChoice)
    }

    public var volumeControl: VolumeControlKind { volumeControlOverride ?? skin.volumeControl }

    public var model: AmpModel { ampAddress?.model ?? .h590 }

    public var capabilities: ModelCapabilities { ModelCapabilities.capabilities(for: model.id) }

    // MARK: Streamer play guard

    /// The highest amp volume at which the app starts the amp's streamer (C2, owner default 70), clamped to the model's
    /// volume range.
    public var maxStreamerPlayVolume: Int {
        get { clampToVolumeRange(streamerGuard.maxPlayVolume) }
        set {
            guard streamerPlaySettingsEditable else { return }
            streamerGuard.maxPlayVolume = clampToVolumeRange(newValue)
        }
    }

    /// The Stepper's bounds for `maxStreamerPlayVolume`: the model's volume range, the same source as the clamp.
    public var streamerPlayCeilingRange: ClosedRange<Int> { capabilities.volumeRange }

    /// The streamer row the play guard may use: the exact model-id row (C7), and none for an assumed model (#51).
    var streamerPolicySpec: StreamerSpec? {
        guard let address = ampAddress, address.modelSource != .assumed else { return nil }
        return ModelCapabilities.exactMatch(address.modelID)?.streamer
    }

    /// Picks the model in Settings or Setup: nil is "Not sure" (keeps the id for the controls, marks it assumed).
    public func setModel(_ id: String?) {
        guard let current = ampAddress else { return }
        ampAddress?.setModel(id ?? current.modelID, source: id == nil ? .assumed : .userChosen)
    }

    /// The picker's selection: nil while the model is assumed.
    public var chosenModelID: String? {
        guard let address = ampAddress, address.modelSource != .assumed else { return nil }
        return address.modelID
    }

    /// The picker row for "Not sure", naming the model whose controls the app keeps using (the H590 when none is saved).
    public static func notSureModelLabel(modelID: String? = nil) -> String {
        let model = modelID.flatMap { AmpModel.model(id: $0) } ?? .h590
        return "Not sure (\(model.displayName) controls)"
    }

    /// The Settings picker's "Not sure" row, from the saved amp's kept id.
    public var notSureModelLabel: String { Self.notSureModelLabel(modelID: ampAddress?.modelID) }

    /// Shown under the amplifier section while the model is assumed; nil otherwise.
    public var modelSourceNote: String? {
        ampAddress?.modelSource == .assumed
            ? "Model not confirmed: the app does not start playback on the amp's streamer until you choose the model above."
            : nil
    }

    /// How Settings presents streamer playback, from the exact model-id row of a detected or chosen model, as `streamerPlayPolicy`.
    public var streamerPlayMode: StreamerPlayMode {
        StreamerPlayMode(streamerPolicySpec)
    }

    /// The Settings section shows for a model with a streamer, and whenever a latch is set (even after a model change).
    public var showsStreamerPlaySettings: Bool { streamerPlayMode != .noStreamer || streamerPlayLatch != nil }

    /// False while an overriding domain holds the guard state: Settings' ceiling edit and latch clear are refused,
    /// so neither rewrites the real persisted value from the substituted one.
    public var streamerPlaySettingsEditable: Bool { !streamerGuardOverridden }

    /// The footer shown instead of the mode's while edits are refused; nil when editable.
    public var streamerPlayLockedReason: String? {
        streamerGuardOverridden
            ? "These settings come from a launch argument or a system default for this run, so streamer playback stays off. Relaunch without it to change them."
            : nil
    }

    /// Set by the play guard after a volume excursion; streamer playback stays off until the user clears it.
    public var streamerPlayLatch: PlayRefusal? {
        get { streamerGuard.latch }
        set { streamerGuard.latch = newValue }
    }

    /// The last stream this app started on the amp's renderer (`PushLedger`).
    public var lastOwnStreamURI: String? {
        get { streamerGuard.lastOwnStreamURI }
        set { streamerGuard.lastOwnStreamURI = newValue }
    }

    /// The guard's policy for one start. The behaviour and the streamer input come only from an exact model-id row
    /// of a detected or chosen model (C7): an unknown or assumed id is `.unmeasured` with no streamer input.
    public func streamerPlayPolicy(allowUnmeasured: Bool) -> PlayPolicy {
        let streamer = streamerPolicySpec
        return PlayPolicy(behaviour: streamer?.playVolume ?? .unmeasured, streamerInput: streamer?.input,
                          ceiling: maxStreamerPlayVolume, allowUnmeasured: allowUnmeasured, latched: streamerPlayLatch != nil)
    }

    private func clampToVolumeRange(_ value: Int) -> Int {
        let range = streamerPlayCeilingRange
        return min(range.upperBound, max(range.lowerBound, value))
    }

    public var inputs: [InputItem] { InputCatalog.items(model: model, settings: inputSettings) }

    public var enabledInputs: [InputItem] { InputCatalog.enabledItems(model: model, settings: inputSettings) }

    public func input(number: Int) -> InputItem? { InputCatalog.item(number: number, model: model, settings: inputSettings) }

    public func inputName(_ number: Int) -> String? { input(number: number)?.name }

    public func update(_ setting: InputSetting) {
        inputSettings = InputCatalog.updating(inputSettings, with: setting)
    }

    /// Adds a user skin from its JSON. A skin whose id collides with an existing one replaces it.
    public func addUserSkin(json: Data) throws -> Skin {
        let skin = try Skin.decode(json: json)
        userSkins.removeAll { $0.id == skin.id }
        userSkins.append(skin)
        return skin
    }

    public func forgetAmp() {
        ampAddress = nil
    }

    // MARK: Storage helpers

    private func store<T: Encodable>(_ value: T, key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }

    /// New keys win; otherwise the old single `skinID` (if the user ever picked one) is migrated into its matching
    /// slot and rewritten as the pair, so the legacy key is read exactly once.
    /// NOTE: build f7c36c7 migrated the legacy skin into BOTH slots. Installs that ran it have `light == dark`; that
    /// pair is repaired once (flag `pairingRepaired`), after which a deliberate same-skin pair is left alone.
    private static func loadPairing(from defaults: UserDefaults) -> SkinPairing {
        let light = defaults.string(forKey: Key.lightSkinID)
        let dark = defaults.string(forKey: Key.darkSkinID)
        if light != nil || dark != nil {
            var pairing = SkinPairing(lightID: light ?? SkinPairing.default.lightID, darkID: dark ?? SkinPairing.default.darkID)
            if !defaults.bool(forKey: Key.pairingRepaired) {
                if pairing.lightID == pairing.darkID {
                    pairing = SkinPairing(migratingSingle: pairing.lightID)
                    defaults.set(pairing.lightID, forKey: Key.lightSkinID)
                    defaults.set(pairing.darkID, forKey: Key.darkSkinID)
                }
                defaults.set(true, forKey: Key.pairingRepaired)
            }
            return pairing
        }
        defaults.set(true, forKey: Key.pairingRepaired)
        guard let legacy = defaults.string(forKey: Key.skinID) else { return .default }
        let migrated = SkinPairing(migratingSingle: legacy)
        defaults.set(migrated.lightID, forKey: Key.lightSkinID)
        defaults.set(migrated.darkID, forKey: Key.darkSkinID)
        defaults.removeObject(forKey: Key.skinID)
        return migrated
    }

    /// Absent: the defaults. Present but unreadable, or present in a domain that overrides the app's own (a launch
    /// argument, the registration domain, the global domain): latched with the ceiling at the model's minimum, so a bad
    /// or injected value can only switch streamer playback off, never raise the ceiling or clear the latch.
    private static func loadStreamerGuard(from defaults: UserDefaults) -> StreamerGuardSettings {
        let unreadable = StreamerGuardSettings(maxPlayVolume: 0, latch: .settingsUnreadable)
        guard !streamerGuardIsOverridden(defaults) else { return unreadable }
        guard defaults.object(forKey: Key.streamerGuard) != nil else { return StreamerGuardSettings() }
        return load(StreamerGuardSettings.self, key: Key.streamerGuard, from: defaults) ?? unreadable
    }

    /// True when an overriding domain sets the host, port or model id without also setting the source: the stored
    /// source then describes a different amp or model, so the pair reads as assumed (#51).
    private static func ampAddressIsOverridden(_ defaults: UserDefaults) -> Bool {
        let overriding = [UserDefaults.argumentDomain, UserDefaults.registrationDomain].map { defaults.volatileDomain(forName: $0) }
            + [defaults.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]]
        return overriding.contains { domain in
            [Key.ampHost, Key.ampPort, Key.ampModelID].contains { domain[$0] != nil } && domain[Key.ampModelSource] == nil
        }
    }

    private static func streamerGuardIsOverridden(_ defaults: UserDefaults) -> Bool {
        let overriding = [UserDefaults.argumentDomain, UserDefaults.registrationDomain].map { defaults.volatileDomain(forName: $0) }
            + [defaults.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]]
        return overriding.contains(where: { $0[Key.streamerGuard] != nil })
    }

    private struct LossyElement<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: any Decoder) { value = try? T(from: decoder) }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

/// The play guard's persisted state, stored as one JSON value (see `SettingsStore.Key.streamerGuard`).
/// A missing field takes its default, so a field added later does not make every stored value unreadable (latched);
/// a present field that does not decode (an unknown latch reason, a wrong type) still fails the whole value.
struct StreamerGuardSettings: Codable, Equatable, Sendable {
    var maxPlayVolume = 70
    var latch: PlayRefusal?
    var lastOwnStreamURI: String?

    init(maxPlayVolume: Int = 70, latch: PlayRefusal? = nil, lastOwnStreamURI: String? = nil) {
        self.maxPlayVolume = maxPlayVolume
        self.latch = latch
        self.lastOwnStreamURI = lastOwnStreamURI
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxPlayVolume = try c.decodeIfPresent(Int.self, forKey: .maxPlayVolume) ?? 70
        latch = try c.decodeIfPresent(PlayRefusal.self, forKey: .latch)
        lastOwnStreamURI = try c.decodeIfPresent(String.self, forKey: .lastOwnStreamURI)
    }
}

/// How Settings presents streamer playback for one model row; derived from `StreamerSpec.playVolume`, the same
/// value the play guard's precheck reads.
public enum StreamerPlayMode: Equatable, Sendable {
    /// No exact row with a streamer: no limit, no switch (a set latch still shows).
    case noStreamer
    /// `.unmeasured`: the guard runs only while the session switch is on.
    case experimental
    /// `.unsafe`: the guard never plays.
    case unsafe
    /// `.inert`, `.followsAtPlay`, `.followsAtSet`: the guard runs without the switch.
    case measured

    public init(_ streamer: StreamerSpec?) {
        guard let streamer else { self = .noStreamer; return }
        switch streamer.playVolume {
        case .unmeasured: self = .experimental
        case .unsafe: self = .unsafe
        case .inert, .followsAtPlay, .followsAtSet: self = .measured
        }
    }

    public var showsCeiling: Bool { self == .experimental || self == .measured }

    public var showsSessionSwitch: Bool { self == .experimental }

    public var footer: String {
        switch self {
        case .noStreamer: PlayRefusal.noStreamer.message
        case .experimental: "The app reads the amp's volume before every start on its streamer and refuses above this limit. Playing there is experimental for this model; the switch is off at every launch."
        case .unsafe: PlayRefusal.unsafe.message
        case .measured: "The app reads the amp's volume before every start on its streamer and refuses above this limit."
        }
    }
}
