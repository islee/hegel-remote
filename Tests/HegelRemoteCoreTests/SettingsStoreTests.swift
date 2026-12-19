import Foundation
import HegelProtocol
import Testing
@testable import HegelRemoteCore

/// Each test gets its own UserDefaults suite so nothing leaks between tests or into the simulator's app.
@MainActor
func makeDefaults() -> UserDefaults {
    let name = "HegelRemoteTests-\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
}

@Suite @MainActor struct SettingsStoreTests {
    @Test func firstLaunchDefaults() {
        let s = SettingsStore(defaults: makeDefaults())
        #expect(s.ampAddress == nil)
        #expect(s.skin == .silver && s.volumeControl == .wheel)
        #expect(s.customButtons == [.exampleLateNight])
        #expect(s.inputs.count == 12 && s.enabledInputs.count == 12)
        #expect(s.plexClientID.hasPrefix("hegel-remote-"))
    }

    @Test func everythingPersistsAcrossInstances() throws {
        let defaults = makeDefaults()
        let a = SettingsStore(defaults: defaults)
        a.ampAddress = AmpAddress(host: "127.0.0.1", port: 50002, modelID: "h390", name: "Desk")
        a.skinPairing = SkinPairing(lightID: "oled", darkID: "black")
        a.appearance = .dark
        a.iconChoice = .model("H590")
        a.iconFollowsModel = false
        a.volumeControlOverride = .slider
        a.update(InputSetting(number: 1, name: "Pontus", isEnabled: true, playback: .target(.plexamp(host: "192.0.2.187"))))
        a.update(InputSetting(number: 2, isEnabled: false))
        a.customButtons = []
        _ = try a.addUserSkin(json: try Skin.oled.encodeJSON().replacingID("custom"))

        let b = SettingsStore(defaults: defaults)
        #expect(b.ampAddress == a.ampAddress)
        #expect(b.model == .h390 && b.capabilities.support == .untested)
        #expect(b.skinPairing == a.skinPairing && b.appearance == .dark && b.skin == .black)
        #expect(b.iconChoice == .model("H590") && b.iconFollowsModel == false)
        #expect(b.volumeControl == .slider)
        #expect(b.input(number: 1)?.name == "Pontus")
        #expect(b.input(number: 1)?.playbackTarget == .plexamp(host: "192.0.2.187", port: 32500))
        #expect(b.enabledInputs.map(\.number).contains(2) == false)
        #expect(b.customButtons.isEmpty, "an emptied list must not come back as the example preset")
        #expect(b.userSkins.map(\.id) == ["custom"] && b.allSkins.count == 4)
        #expect(b.plexClientID == a.plexClientID)
    }

    @Test func launchArgumentStyleScalarsAreRead() {
        // Simulates `-skinID oled` (the legacy key) from the arguments domain by writing plain keys.
        let defaults = makeDefaults()
        defaults.set("oled", forKey: "skinID")
        defaults.set("slider", forKey: "volumeControl")
        let s = SettingsStore(defaults: defaults)
        // A legacy dark skin lands in the dark slot.
        s.systemIsDark = true
        #expect(s.skin == .oled && s.volumeControl == .slider)
    }

    @Test func ampAddressIsOneStoredValue() throws {
        let d = makeDefaults()
        let a = AmpAddress(host: "10.0.0.1", port: 50002, modelID: "h390", modelSource: .userChosen, name: "Desk")
        let s = SettingsStore(defaults: d)
        s.ampAddress = a
        #expect(d.dictionary(forKey: "ampAddress") != nil)
        for key in ["ampHost", "ampPort", "ampModelID", "ampModelSource", "ampName"] {
            #expect(d.object(forKey: key) == nil)
        }
        #expect(SettingsStore(defaults: d).ampAddress == a)
        s.forgetAmp()
        #expect(d.object(forKey: "ampAddress") == nil)
        #expect(SettingsStore(defaults: d).ampAddress == nil)

        func parsed(_ d: [String: Any]) -> AmpAddress? { AmpAddress(storedDictionary: d) }
        #expect(parsed(["host": "h", "port": "50001"])?.port == 50001)
        #expect(parsed(["host": "h", "port": 0]) == nil)
        #expect(parsed(["host": "h", "port": "x"]) == nil)
        #expect(parsed(["host": "h", "port": 70000]) == nil)
        #expect(parsed(["host": "h"])?.port == 50001)
        #expect(parsed(["host": ""]) == nil)
        #expect(parsed(["host": "h", "modelSource": "userChosen"])?.modelID == AmpModel.h590.id)
        #expect(parsed(["host": "h", "modelSource": "userChosen"])?.modelSource == .assumed)
        #expect(parsed(["host": "h", "modelID": "h390", "modelSource": "bogus"])?.modelSource == .assumed)
        let launch = try PropertyListSerialization.propertyList(
            from: Data("{host=127.0.0.1;port=50001;modelID=h590;modelSource=userChosen;}".utf8), format: nil) as? [String: Any]
        #expect(launch.flatMap(AmpAddress.init(storedDictionary:))
                == AmpAddress(host: "127.0.0.1", port: 50001, modelID: "h590", modelSource: .userChosen))
    }

    @Test func legacyKeysMigrateLosslessly() {
        let d = makeDefaults()
        d.set("10.0.0.1", forKey: "ampHost")
        d.set(50002, forKey: "ampPort")
        d.set("h390", forKey: "ampModelID")
        d.set("userChosen", forKey: "ampModelSource")
        d.set("Desk", forKey: "ampName")
        let expected = AmpAddress(host: "10.0.0.1", port: 50002, modelID: "h390", modelSource: .userChosen, name: "Desk")
        let s = SettingsStore(defaults: d)
        #expect(s.ampAddress == expected)
        #expect(d.dictionary(forKey: "ampAddress") != nil)
        for key in ["ampHost", "ampPort", "ampModelID", "ampModelSource", "ampName"] {
            #expect(d.object(forKey: key) == nil)
        }
        #expect(SettingsStore(defaults: d).ampAddress == expected)
        s.forgetAmp()
        #expect(SettingsStore(defaults: d).ampAddress == nil)
    }

    @Test func preProvenanceInstallMigratesAsAssumed() {
        let d = makeDefaults()
        d.set("10.0.0.1", forKey: "ampHost")
        d.set(50001, forKey: "ampPort")
        d.set("h590", forKey: "ampModelID")
        let s = SettingsStore(defaults: d)
        #expect(s.ampAddress?.modelSource == .assumed)
        #expect(s.ampAddress?.modelID == "h590")

        let bogus = makeDefaults()
        bogus.set("10.0.0.1", forKey: "ampHost")
        bogus.set("h390", forKey: "ampModelID")
        bogus.set("bogus", forKey: "ampModelSource")
        #expect(SettingsStore(defaults: bogus).ampAddress?.modelSource == .assumed)

        let zeroPort = makeDefaults()
        zeroPort.set("10.0.0.1", forKey: "ampHost")
        zeroPort.set(0, forKey: "ampPort")
        #expect(SettingsStore(defaults: zeroPort).ampAddress?.port == 50001)

        let noHost = makeDefaults()
        noHost.set("", forKey: "ampHost")
        noHost.set(50002, forKey: "ampPort")
        #expect(SettingsStore(defaults: noHost).ampAddress == nil)
        #expect(noHost.object(forKey: "ampHost") == nil)
        #expect(noHost.object(forKey: "ampPort") == nil)
        #expect(noHost.object(forKey: "ampAddress") == nil)
    }

    @Test func legacyKeysWithoutAnIdMigrateAsAssumed() {
        let d = makeDefaults()
        d.set("  10.0.0.1 ", forKey: "ampHost")
        d.set("detected", forKey: "ampModelSource")
        d.set("", forKey: "ampName")
        let s = SettingsStore(defaults: d)
        #expect(s.ampAddress == AmpAddress(host: "10.0.0.1", port: 50001, modelID: "h590", modelSource: .assumed))
        #expect(s.ampAddress?.name == nil)
        #expect(s.streamerPolicySpec == nil)
        #expect(SettingsStore(defaults: d).ampAddress == s.ampAddress)

        let wrongType = makeDefaults()
        wrongType.set("10.0.0.1", forKey: "ampHost")
        wrongType.set(["h390"], forKey: "ampModelID")
        wrongType.set("userChosen", forKey: "ampModelSource")
        #expect(SettingsStore(defaults: wrongType).ampAddress?.modelSource == .assumed)
        #expect(SettingsStore(defaults: wrongType).streamerPolicySpec == nil)
    }

    @Test func leftoverLegacyKeysAreDroppedWhenTheStoredValueExists() {
        let d = makeDefaults()
        d.set(AmpAddress(host: "10.0.0.2", port: 50001, modelID: "h390", modelSource: .userChosen).storedDictionary,
              forKey: "ampAddress")
        d.set("10.0.0.1", forKey: "ampHost")
        d.set(50002, forKey: "ampPort")
        d.set("h590", forKey: "ampModelID")
        d.set("detected", forKey: "ampModelSource")
        d.set("Old", forKey: "ampName")
        let s = SettingsStore(defaults: d)
        #expect(s.ampAddress?.host == "10.0.0.2")
        for key in ["ampHost", "ampPort", "ampModelID", "ampModelSource", "ampName"] {
            #expect(d.object(forKey: key) == nil)
        }
        s.forgetAmp()
        #expect(SettingsStore(defaults: d).ampAddress == nil)
    }

    @Test func pairingDefaultsAndLaunchArguments() {
        let s = SettingsStore(defaults: makeDefaults())
        #expect(s.appearance == .system && s.skinPairing == .default)
        #expect(s.skin == .silver)
        s.systemIsDark = true
        #expect(s.skin == .black)
        s.appearance = .light
        #expect(s.skin == .silver)

        // Launch arguments: `-appearance dark -lightSkinID silver -darkSkinID oled`.
        let defaults = makeDefaults()
        defaults.set("dark", forKey: "appearance")
        defaults.set("silver", forKey: "lightSkinID")
        defaults.set("oled", forKey: "darkSkinID")
        #expect(SettingsStore(defaults: defaults).skin == .oled)
    }

    /// A user who picked one skin before the pairing existed keeps it in its matching slot, and the app still
    /// follows the system theme.
    @Test func legacySkinIDMigratesToItsMatchingSlot() {
        let defaults = makeDefaults()
        defaults.set("black", forKey: "skinID")
        let s = SettingsStore(defaults: defaults)
        #expect(s.skinPairing == SkinPairing(lightID: "silver", darkID: "black"))
        #expect(s.appearance == .system)
        s.systemIsDark = false
        #expect(s.skin == .silver)
        s.systemIsDark = true
        #expect(s.skin == .black)
        // Migrated once: the pair is stored, the legacy key is gone, and a later instance reads the pair.
        #expect(defaults.string(forKey: "skinID") == nil)
        s.skinPairing.lightID = "oled"
        let again = SettingsStore(defaults: defaults)
        #expect(again.skinPairing == SkinPairing(lightID: "oled", darkID: "black"))
    }

    /// Build f7c36c7 stored the legacy skin in both slots; that pair is repaired once, then left alone.
    @Test func bothSlotsPairFromEarlierBuildIsRepairedOnce() {
        let defaults = makeDefaults()
        defaults.set("black", forKey: "lightSkinID")
        defaults.set("black", forKey: "darkSkinID")
        let s = SettingsStore(defaults: defaults)
        #expect(s.skinPairing == SkinPairing(lightID: "silver", darkID: "black"))
        // A deliberate same-skin pair chosen after the repair stays.
        s.skinPairing = SkinPairing(lightID: "oled", darkID: "oled")
        let again = SettingsStore(defaults: defaults)
        #expect(again.skinPairing == SkinPairing(lightID: "oled", darkID: "oled"))
    }

    @Test func newKeysBeatTheLegacyKey() {
        let defaults = makeDefaults()
        defaults.set("oled", forKey: "skinID")
        defaults.set("silver", forKey: "lightSkinID")
        let s = SettingsStore(defaults: defaults)
        #expect(s.skinPairing == SkinPairing(lightID: "silver", darkID: SkinPairing.default.darkID))
    }

    @Test func userSkinCanFillASlot() throws {
        let s = SettingsStore(defaults: makeDefaults())
        let custom = try s.addUserSkin(json: try Skin.oled.encodeJSON().replacingID("custom"))
        s.skinPairing.darkID = custom.id
        s.appearance = .dark
        #expect(s.skin.id == "custom")
    }

    @Test func iconFollowsTheModelByDefault() {
        let s = SettingsStore(defaults: makeDefaults())
        // No amp yet: the model falls back to H590, which has an icon.
        #expect(s.iconFollowsModel && s.effectiveIconChoice == .model("H590"))
        s.ampAddress = AmpAddress(host: "h", modelID: "h590")
        #expect(s.effectiveIconChoice == .model("H590"))
        s.ampAddress = AmpAddress(host: "h", modelID: "h390")
        #expect(s.effectiveIconChoice == .default)  // no H390 artwork yet
        // Turning it off applies the stored choice.
        s.iconFollowsModel = false
        #expect(s.effectiveIconChoice == .default)
        s.iconChoice = .model("H590")
        #expect(s.effectiveIconChoice == .model("H590"))
    }

    @Test func forgetAndUnknownSkinFallBack() {
        let s = SettingsStore(defaults: makeDefaults())
        s.ampAddress = AmpAddress(host: "h")
        s.forgetAmp()
        #expect(s.ampAddress == nil)
        s.skinPairing = SkinPairing(lightID: "missing", darkID: "missing")
        #expect(s.skin == .silver)
        s.systemIsDark = true
        #expect(s.skin == .black)
    }
}

@Suite @MainActor struct InputSettingsPersistenceTests {
    @Test func inputSettingsDecodePerElement() throws {
        let defaults = makeDefaults()
        let json = #"[{"number":1,"name":"A","isEnabled":true},{"number":"x"},{"number":3,"name":"C","isEnabled":true}]"#
        defaults.set(Data(json.utf8), forKey: "inputSettings")
        let s = SettingsStore(defaults: defaults)
        #expect(s.inputSettings.map(\.number) == [1, 3])
        #expect(s.inputSettings.map(\.name) == ["A", "C"])
    }

    @Test func noTargetOnNetworkPersists() {
        let defaults = makeDefaults()
        let a = SettingsStore(defaults: defaults)
        a.update(InputSetting(number: 12, playback: .noTarget))
        a.update(InputSetting(number: 2, isEnabled: false))
        let b = SettingsStore(defaults: defaults)
        #expect(b.input(number: 12)?.playback == .noTarget)
        #expect(b.input(number: 12)?.playbackTarget == nil)
        #expect(b.input(number: 2)?.playback == .automatic)
        #expect(b.input(number: 2)?.isEnabled == false)
    }

    @Test func blobFromOlderBuildLoads() {
        let defaults = makeDefaults()
        let json = #"[{"number":1,"name":"Pontus","isEnabled":true,"playbackTarget":{"plexamp":{"host":"192.0.2.187","port":32500}}},{"number":2,"isEnabled":false}]"#
        defaults.set(Data(json.utf8), forKey: "inputSettings")
        let s = SettingsStore(defaults: defaults)
        #expect(s.input(number: 1)?.playback == .target(.plexamp(host: "192.0.2.187", port: 32500)))
        #expect(s.input(number: 2)?.playback == .automatic)
        #expect(s.input(number: 2)?.isEnabled == false)
    }
}

extension Data {
    func replacingID(_ id: String) throws -> Data {
        var skin = try Skin.decode(json: self)
        skin.id = id
        return try skin.encodeJSON()
    }
}
