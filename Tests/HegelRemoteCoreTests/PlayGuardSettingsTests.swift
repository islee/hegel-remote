import Foundation
import HegelProtocol
@testable import HegelRemoteCore
import Testing

extension PlayGuardTests {
    @Test func streamerPlayModeMapsEveryBehaviour() {
        for b in UPnPVolumeBehaviour.allCases {
            let spec = StreamerSpec(input: 12, descriptionPort: 38400, descriptionPath: "/d.xml", airPlayInfoPort: 7000,
                                    playVolume: b)
            let expected: StreamerPlayMode
            switch b {
            case .unmeasured: expected = .experimental
            case .unsafe: expected = .unsafe
            case .inert, .followsAtPlay, .followsAtSet: expected = .measured
            }
            #expect(StreamerPlayMode(spec) == expected)
        }
        #expect(StreamerPlayMode(nil) == .noStreamer)
        for mode in [StreamerPlayMode.noStreamer, .experimental, .unsafe, .measured] {
            #expect(mode.showsCeiling == (mode == .experimental || mode == .measured))
            #expect(mode.showsSessionSwitch == (mode == .experimental))
        }
        #expect(StreamerPlayMode.unsafe.footer == PlayRefusal.unsafe.message)
    }

    @Test func streamerPlayModeUsesTheExactRowOnly() {
        let d = makeDefaults()
        let settings = SettingsStore(defaults: d)
        #expect(settings.streamerPlayMode == .noStreamer)
        #expect(settings.showsStreamerPlaySettings == false)
        settings.ampAddress = AmpAddress(host: "127.0.0.1", modelID: AmpModel.h590.id, modelSource: .userChosen)
        #expect(settings.streamerPlayMode == StreamerPlayMode(ModelCapabilities.exactMatch(AmpModel.h590.id)?.streamer))
        #expect(settings.streamerPlayMode != .noStreamer)
        #expect(settings.showsStreamerPlaySettings == true)
        settings.ampAddress = AmpAddress(host: "127.0.0.1", modelID: "not-a-model", modelSource: .userChosen)
        #expect(settings.capabilities.modelID == AmpModel.h590.id)
        #expect(settings.streamerPlayMode == .noStreamer)
        #expect(settings.showsStreamerPlaySettings == false)
        settings.ampAddress = AmpAddress(host: "127.0.0.1", modelID: AmpModel.h390.id, modelSource: .userChosen)
        #expect(settings.streamerPlayMode == .noStreamer)
    }

    @Test func modelSourceIsRecordedAndDefaultsToAssumed() {
        #expect(AmpAddress.parse("10.0.0.2")?.modelSource == .assumed)
        let detected = AmpAddress(host: "h", port: 1, detected: .h390)
        #expect(detected.modelID == AmpModel.h390.id && detected.modelSource == .detected)
        let unknown = AmpAddress(host: "h", port: 1, detected: nil)
        #expect(unknown.modelID == AmpModel.h590.id && unknown.modelSource == .assumed)
        let d = makeDefaults()
        let settings = SettingsStore(defaults: d)
        settings.ampAddress = AmpAddress(host: "127.0.0.1", modelID: AmpModel.h390.id, modelSource: .userChosen)
        #expect(SettingsStore(defaults: d).ampAddress?.modelSource == .userChosen)
        settings.setModel("h390")
        #expect(settings.ampAddress?.modelSource == .userChosen)
        #expect(SettingsStore(defaults: d).ampAddress?.modelSource == .userChosen)
        #expect(settings.chosenModelID == "h390")
        #expect(settings.modelSourceNote == nil)
        settings.setModel(nil)
        #expect(settings.ampAddress?.modelSource == .assumed)
        #expect(settings.ampAddress?.modelID == "h390")
        #expect(settings.chosenModelID == nil)
        #expect(settings.modelSourceNote != nil)
    }

    private static let stored = AmpAddress(host: "10.0.0.1", port: 50001, modelID: "h390", modelSource: .userChosen, name: "Desk")

    @Test func argumentAddressSuppliesAllOrNone() {
        let d = makeDefaults()
        SettingsStore(defaults: d).ampAddress = Self.stored
        let whole: [String: Any] = ["host": "127.0.0.1", "port": "50001", "modelID": "h590", "modelSource": "userChosen"]
        let s = SettingsStore(defaults: d, overriding: .init(argument: ["ampAddress": whole]))
        #expect(s.ampAddress == AmpAddress(host: "127.0.0.1", port: 50001, modelID: "h590", modelSource: .userChosen))
        #expect(s.ampAddressOverridden)
        #expect(s.streamerPolicySpec != nil)
        var noSource = whole
        noSource["modelSource"] = nil
        let t = SettingsStore(defaults: d, overriding: .init(argument: ["ampAddress": noSource]))
        #expect(t.ampAddress?.modelSource == .assumed)
        #expect(t.streamerPolicySpec == nil)
        let u = SettingsStore(defaults: d, overriding: .init(argument: ["ampAddress": "NO"]))
        #expect(u.ampAddress == nil)
        #expect(u.ampAddressOverridden)
    }

    @Test func legacyKeyOverrideSuppliesNoAddress() {
        let d = makeDefaults()
        SettingsStore(defaults: d).ampAddress = Self.stored
        let cases: [SettingsStore.OverridingDomains] = [
            .init(argument: ["ampModelSource": "detected"]),
            .init(argument: ["ampModelID": "h590"]),
            .init(argument: ["ampHost": "10.0.0.9"]),
            .init(argument: ["ampPort": "50002"]),
            .init(argument: ["ampName": "x"]),
            .init(global: ["ampModelSource": "detected"]),
            .init(registration: ["ampAddress": Self.stored.storedDictionary]),
        ]
        for overriding in cases {
            let s = SettingsStore(defaults: d, overriding: overriding)
            #expect(s.ampAddress == nil)
            #expect(s.streamerPolicySpec == nil)
            #expect(s.ampAddressOverridden)
        }
        #expect(SettingsStore(defaults: d, overriding: .init()).ampAddress == Self.stored)

        let d2 = makeDefaults()
        d2.set("10.0.0.1", forKey: "ampHost")
        d2.set(50001, forKey: "ampPort")
        d2.set("h590", forKey: "ampModelID")
        let s = SettingsStore(defaults: d2, overriding: .init(argument: ["ampModelSource": "detected"]))
        #expect(s.ampAddress == nil)
        #expect(d2.string(forKey: "ampHost") == "10.0.0.1")
        #expect(d2.object(forKey: "ampAddress") == nil)
        let migrated = SettingsStore(defaults: d2, overriding: .init())
        #expect(migrated.ampAddress?.modelSource == .assumed)
        #expect(migrated.ampAddress?.host == "10.0.0.1")
    }

    @Test func saveDuringOverrideIsNotPersisted() {
        let d = makeDefaults()
        SettingsStore(defaults: d).ampAddress = Self.stored
        let before = d.dictionary(forKey: "ampAddress") as NSDictionary?
        let argument: [String: Any] = ["ampAddress": ["host": "127.0.0.1", "modelID": "h390", "modelSource": "userChosen"] as [String: Any]]
        let s = SettingsStore(defaults: d, overriding: .init(argument: argument))
        s.ampAddress?.name = "x"
        s.setModel("h590")
        #expect(s.ampAddress?.modelSource == .userChosen)
        s.ampAddress = AmpAddress(host: "10.0.0.7")
        s.forgetAmp()
        #expect(d.dictionary(forKey: "ampAddress") as NSDictionary? == before)
        #expect(SettingsStore(defaults: d, overriding: .init()).ampAddress == Self.stored)
    }

    @Test func notSureLabelNamesTheKeptModel() {
        let settings = SettingsStore(defaults: makeDefaults())
        #expect(settings.notSureModelLabel == "Not sure (H590 controls)")
        settings.ampAddress = AmpAddress(host: "h", modelID: AmpModel.h390.id, modelSource: .assumed)
        #expect(settings.notSureModelLabel == "Not sure (\(AmpModel.h390.displayName) controls)")
        #expect(SettingsStore.notSureModelLabel() == "Not sure (H590 controls)")
    }

    @Test func assumedModelHasNoStreamerMode() {
        let settings = SettingsStore(defaults: makeDefaults())
        settings.ampAddress = AmpAddress(host: "127.0.0.1")
        #expect(settings.streamerPlayMode == .noStreamer)
        #expect(settings.showsStreamerPlaySettings == false)
        settings.setModel("h590")
        #expect(settings.streamerPlayMode == StreamerPlayMode(ModelCapabilities.exactMatch("h590")?.streamer))
    }

    @Test func ceilingRangeIsTheModelVolumeRange() {
        let d = makeDefaults()
        let settings = SettingsStore(defaults: d)
        let range = settings.streamerPlayCeilingRange
        #expect(range == settings.capabilities.volumeRange)
        #expect(range.contains(70))
        settings.maxStreamerPlayVolume = range.upperBound + 1
        #expect(settings.maxStreamerPlayVolume == range.upperBound)
        settings.maxStreamerPlayVolume = range.lowerBound - 1
        #expect(settings.maxStreamerPlayVolume == range.lowerBound)
        settings.maxStreamerPlayVolume = 55
        #expect(SettingsStore(defaults: d).maxStreamerPlayVolume == 55)
    }

    @Test func sessionSwitchIsNeverPersisted() {
        let d = makeDefaults()
        let settings = SettingsStore(defaults: d)
        let controller = AmpController(settings: settings)
        let before = NSDictionary(dictionary: d.dictionaryRepresentation())
        controller.allowStreamerPlay = true
        #expect(NSDictionary(dictionary: d.dictionaryRepresentation()) == before)
        #expect(d.object(forKey: "allowStreamerPlay") == nil)
        #expect(AmpController(settings: SettingsStore(defaults: d)).allowStreamerPlay == false)
        #expect(settings.streamerPlayPolicy(allowUnmeasured: false).allowUnmeasured == false)
    }

    @Test func latchClearsOnlyThroughTheConfirmedAction() async {
        let d = makeDefaults()
        let settings = SettingsStore(defaults: d)
        let controller = AmpController(settings: settings)
        settings.streamerPlayLatch = .volumeUp
        #expect(settings.showsStreamerPlaySettings == true)
        settings.maxStreamerPlayVolume = 60
        #expect(SettingsStore(defaults: d).streamerPlayLatch == .volumeUp)
        controller.allowStreamerPlay = true
        #expect(SettingsStore(defaults: d).streamerPlayLatch == .volumeUp)
        controller.allowStreamerPlay = false
        controller.settingsDidChange()
        #expect(settings.streamerPlayLatch == .volumeUp)
        #expect(SettingsStore(defaults: d).streamerPlayLatch == .volumeUp)
        await controller.clearStreamerPlayLatch()
        #expect(settings.streamerPlayLatch == nil)
        let fresh = SettingsStore(defaults: d)
        #expect(fresh.streamerPlayLatch == nil)
        #expect(fresh.maxStreamerPlayVolume == 60)
        #expect(settings.showsStreamerPlaySettings == false)
    }

    @Test func overriddenGuardStateRefusesEdits() async {
        let d = makeDefaults()
        let a = SettingsStore(defaults: d)
        a.maxStreamerPlayVolume = 60
        a.streamerPlayLatch = .volumeUp
        let blob = d.data(forKey: "streamerGuard")
        let saved = d.volatileDomain(forName: UserDefaults.argumentDomain)
        var probe = saved
        probe["streamerGuard"] = Data(#"{"maxPlayVolume":100}"#.utf8)
        d.setVolatileDomain(probe, forName: UserDefaults.argumentDomain)
        defer { d.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
        let b = SettingsStore(defaults: d)
        #expect(b.streamerPlaySettingsEditable == false)
        #expect(b.streamerPlayLockedReason != nil)
        #expect(b.streamerPlayLatch == .settingsUnreadable)
        b.maxStreamerPlayVolume = 90
        #expect(b.maxStreamerPlayVolume == b.streamerPlayCeilingRange.lowerBound)
        await AmpController(settings: b).clearStreamerPlayLatch()
        #expect(b.streamerPlayLatch == .settingsUnreadable)
        d.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        #expect(d.data(forKey: "streamerGuard") == blob)
        let c = SettingsStore(defaults: d)
        #expect(c.maxStreamerPlayVolume == 60)
        #expect(c.streamerPlayLatch == .volumeUp)
        #expect(c.streamerPlaySettingsEditable == true)
    }

    @Test func unreadableBlobClearsButKeepsTheMinimumCeiling() async {
        let d = makeDefaults()
        d.set("NO", forKey: "streamerGuard")
        let settings = SettingsStore(defaults: d)
        #expect(settings.streamerPlaySettingsEditable == true)
        #expect(settings.streamerPlayLatch == .settingsUnreadable)
        let low = settings.streamerPlayCeilingRange.lowerBound
        #expect(settings.maxStreamerPlayVolume == low)
        await AmpController(settings: settings).clearStreamerPlayLatch()
        #expect(settings.streamerPlayLatch == nil)
        #expect(settings.maxStreamerPlayVolume == low)
        let fresh = SettingsStore(defaults: d)
        #expect(fresh.streamerPlayLatch == nil)
        #expect(fresh.maxStreamerPlayVolume == low)
    }
}
