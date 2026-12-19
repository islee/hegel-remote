// SettingsStore.swift: everything the app persists, as one observable object over UserDefaults.
//
// Purpose: a single source of truth for the remembered amp, skin choice, control choice, input settings,
//   custom buttons, user skins and media servers (a JSON list, decoded per element; URLs re-validated on load).
//   Views bind to it; intents read it; tests give it an isolated suite.
// Context: free-account signing (no App Groups), so plain UserDefaults is enough: intents run inside the app
//   process. Scalars stay under plain keys (launch arguments such as `-lightSkinID silver` override them); the amp
//   address is one dictionary value that only the argument domain may supply, whole, else the run has no amp; while
//   overridden, address edits are session-only; the scalar address keys of earlier builds are migrated once and
//   removed (`loadAmpAddress`). Collections are JSON blobs.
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
        static let ampAddress = "ampAddress"
        /// The scalar keys of builds before #68: read once, to migrate, then removed.
        enum Legacy {
            static let host = "ampHost", port = "ampPort", modelID = "ampModelID", modelSource = "ampModelSource", name = "ampName"
            static let all = [host, port, modelID, modelSource, name]
        }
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

    /// The UserDefaults domains that override the app's own: launch arguments, registration, global. A seam so tests
    /// never set the process-wide argument domain.
    struct OverridingDomains {
        var argument: [String: Any] = [:]
        var registration: [String: Any] = [:]
        var global: [String: Any] = [:]

        static func live(_ defaults: UserDefaults) -> OverridingDomains {
            OverridingDomains(argument: defaults.volatileDomain(forName: UserDefaults.argumentDomain),
                              registration: defaults.volatileDomain(forName: UserDefaults.registrationDomain),
                              global: defaults.persistentDomain(forName: UserDefaults.globalDomain) ?? [:])
        }

        func holdsAny(_ keys: [String]) -> Bool {
            [argument, registration, global].contains { domain in keys.contains { domain[$0] != nil } }
        }
    }

    private let defaults: UserDefaults

    public var ampAddress: AmpAddress? {
        didSet {
            guard !ampAddressOverridden else { return }
            if let ampAddress {
                defaults.set(ampAddress.storedDictionary, forKey: Key.ampAddress)
            } else {
                defaults.removeObject(forKey: Key.ampAddress)
            }
        }
    }

    /// True when a launch argument or another overriding domain decides the address for this run; edits are then session-only (#68).
    let ampAddressOverridden: Bool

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

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, overriding: .live(defaults))
    }

    init(defaults: UserDefaults, overriding: OverridingDomains) {
        self.defaults = defaults
        (ampAddress, ampAddressOverridden) = Self.loadAmpAddress(from: defaults, overriding: overriding)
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
        streamerGuardOverridden = overriding.holdsAny([Key.streamerGuard])
        streamerGuard = Self.loadStreamerGuard(from: defaults, overridden: streamerGuardOverridden)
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
    /// It also carries the renderer model names the guard requires (#67).
    public func streamerPlayPolicy(allowUnmeasured: Bool) -> PlayPolicy {
        let streamer = streamerPolicySpec
        return PlayPolicy(behaviour: streamer?.playVolume ?? .unmeasured, streamerInput: streamer?.input,
                          rendererModelNames: streamer?.rendererModelNames ?? [], ceiling: maxStreamerPlayVolume, allowUnmeasured: allowUnmeasured, latched: streamerPlayLatch != nil)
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
    private static func loadStreamerGuard(from defaults: UserDefaults, overridden: Bool) -> StreamerGuardSettings {
        let unreadable = StreamerGuardSettings(maxPlayVolume: 0, latch: .settingsUnreadable)
        guard !overridden else { return unreadable }
        guard defaults.object(forKey: Key.streamerGuard) != nil else { return StreamerGuardSettings() }
        return load(StreamerGuardSettings.self, key: Key.streamerGuard, from: defaults) ?? unreadable
    }

    /// Which branch wins, in order: (1) the argument domain's `ampAddress` supplies the whole address, or nothing when
    /// unreadable; (2) any other overriding domain naming `ampAddress` or a pre-#68 scalar key supplies nothing, so a stale
    /// `-ampHost` recipe never reaches the stored amp and no id or source pairs with another domain's host; (3) the stored
    /// dictionary, after dropping leftover scalar keys; (4) the legacy scalar keys, migrated as the #51 loader read them
    /// (absent or unknown source: assumed), stored as the dictionary and removed. The flag is true for 1 and 2.
    /// Not handled (#70 N2): ByHost and managed preference domains are not in `OverridingDomains`, so a value there is unseen.
    private static func loadAmpAddress(from d: UserDefaults, overriding o: OverridingDomains) -> (AmpAddress?, Bool) {
        if let value = o.argument[Key.ampAddress] {
            return ((value as? [String: Any]).flatMap(AmpAddress.init(storedDictionary:)), true)
        }
        if o.holdsAny([Key.ampAddress] + Key.Legacy.all) { return (nil, true) }
        if d.object(forKey: Key.ampAddress) != nil {
            Key.Legacy.all.forEach { d.removeObject(forKey: $0) }
            return (d.dictionary(forKey: Key.ampAddress).flatMap(AmpAddress.init(storedDictionary:)), false)
        }
        var migrated: AmpAddress?
        if let host = d.string(forKey: Key.Legacy.host) {
            var legacy: [String: Any] = ["host": host]
            let port = d.integer(forKey: Key.Legacy.port)
            if (1...65535).contains(port) { legacy["port"] = port }
            if let id = d.string(forKey: Key.Legacy.modelID) { legacy["modelID"] = id }
            if let source = d.string(forKey: Key.Legacy.modelSource) { legacy["modelSource"] = source }
            if let name = d.string(forKey: Key.Legacy.name) { legacy["name"] = name }
            migrated = AmpAddress(storedDictionary: legacy)
        }
        if let migrated { d.set(migrated.storedDictionary, forKey: Key.ampAddress) }
        Key.Legacy.all.forEach { d.removeObject(forKey: $0) }
        return (migrated, false)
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
