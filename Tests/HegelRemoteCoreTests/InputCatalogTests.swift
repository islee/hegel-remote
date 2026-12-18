import Foundation
import HegelProtocol
import Testing
@testable import HegelRemoteCore

@Suite struct InputCatalogTests {
    let settings: [InputSetting] = [
        InputSetting(number: 1, name: "Pontus", isEnabled: true, playback: .target(.plexamp(host: "192.0.2.187"))),
        InputSetting(number: 2, isEnabled: false),
        InputSetting(number: 7, name: "  ", isEnabled: true),
    ]

    @Test func defaultsApplyWhenNothingIsStored() {
        let items = InputCatalog.items(model: .h590, settings: [])
        #expect(items.count == 12)
        #expect(items[11].name == "Network" && items[11].number == 12)
        #expect(items.allSatisfy { $0.isEnabled && $0.playbackTarget == nil && !$0.isRenamed })
    }

    @Test func renameHideAndTargetAreApplied() {
        let items = InputCatalog.items(model: .h590, settings: settings)
        #expect(items[0].name == "Pontus" && items[0].defaultName == "XLR 1" && items[0].isRenamed)
        #expect(items[0].playbackTarget == .plexamp(host: "192.0.2.187", port: 32500))
        #expect(items[1].isEnabled == false)
        // A blank custom name keeps the default.
        #expect(items[6].name == "Coaxial" && !items[6].isRenamed)
        #expect(InputCatalog.enabledItems(model: .h590, settings: settings).map(\.number) == [1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
    }

    @Test func modelWithoutInputTableFallsBackToNumbers() {
        let items = InputCatalog.items(model: .rost, settings: [])
        #expect(items.count == 12 && items[0].name == "Input 1")
    }

    @Test func matchByUserNameDefaultNameNumberAndPrefix() {
        #expect(InputCatalog.match(name: "pontus", model: .h590, settings: settings)?.number == 1)
        #expect(InputCatalog.match(name: " XLR 1 ", model: .h590, settings: settings)?.number == 1)
        #expect(InputCatalog.match(name: "network", model: .h590, settings: settings)?.number == 12)
        #expect(InputCatalog.match(name: "input 11", model: .h590, settings: settings)?.number == 11)
        #expect(InputCatalog.match(name: "5", model: .h590, settings: settings)?.number == 5)
        #expect(InputCatalog.match(name: "pont", model: .h590, settings: settings)?.number == 1)
        // "optical" is ambiguous (three of them) and "tv" does not exist.
        #expect(InputCatalog.match(name: "optical", model: .h590, settings: settings) == nil)
        #expect(InputCatalog.match(name: "tv", model: .h590, settings: settings) == nil)
        #expect(InputCatalog.match(name: "", model: .h590, settings: settings) == nil)
    }

    @Test func updatingReplacesTheEntryForThatNumber() {
        let updated = InputCatalog.updating(settings, with: InputSetting(number: 2, name: "TV", isEnabled: true))
        #expect(updated.filter { $0.number == 2 }.count == 1)
        #expect(updated.first { $0.number == 2 }?.name == "TV")
        #expect(updated.map(\.number) == [1, 2, 7])
    }

    @Test func nextWrapsOverEnabledInputsOnly() {
        #expect(InputCatalog.next(after: 1, model: .h590, settings: settings)?.number == 3)
        #expect(InputCatalog.next(after: 12, model: .h590, settings: settings)?.number == 1)
        #expect(InputCatalog.next(after: nil, model: .h590, settings: settings)?.number == 1)
        let allOff = (1...12).map { InputSetting(number: $0, isEnabled: false) }
        #expect(InputCatalog.next(after: 1, model: .h590, settings: allOff) == nil)
    }
}

@Suite struct ModelCapabilitiesTests {
    @Test func everyModelInHegelKitHasACapabilityRow() {
        for model in AmpModel.all {
            #expect(ModelCapabilities.all.contains { $0.modelID == model.id }, "missing row for \(model.id)")
        }
    }

    @Test func onlyH590IsVerified() {
        #expect(ModelCapabilities.all.filter { $0.support == .verified }.map(\.modelID) == ["h590"])
        #expect(ModelCapabilities.capabilities(for: "H390").pickerLabel == "H390 (untested)")
        #expect(ModelCapabilities.capabilities(for: "nope").modelID == "h590")
        #expect(ModelCapabilities.capabilities(for: "h590").supports(.input))
    }
}

@Suite struct AmpAddressTests {
    @Test func parsesHostAndOptionalPort() {
        #expect(AmpAddress.parse("192.0.2.10") == AmpAddress(host: "192.0.2.10"))
        #expect(AmpAddress.parse(" 127.0.0.1:50002 ") == AmpAddress(host: "127.0.0.1", port: 50002))
        #expect(AmpAddress.parse("amp.local")?.host == "amp.local")
        #expect(AmpAddress.parse("") == nil)
        #expect(AmpAddress.parse("1.2.3.4:") == nil)
        #expect(AmpAddress.parse("1.2.3.4:abc") == nil)
        #expect(AmpAddress.parse("fe80::1:50001") == nil)
    }

    @Test func titleAndDisplayHost() {
        #expect(AmpAddress(host: "h").title == "H590")
        #expect(AmpAddress(host: "h", name: "Living room").title == "H590 · Living room")
        #expect(AmpAddress(host: "h", port: 50002).displayHost == "h:50002")
        #expect(AmpAddress(host: "h", modelID: "h390").model == .h390)
        #expect(AmpAddress(host: "h", modelID: "bogus").model == .h590)
    }
}

/// Test-local mirror of e6903b2's stored shapes (synthesized Codable), standing for a build before the playback choice.
private struct OldInputSetting: Codable, Equatable {
    var number: Int
    var name: String?
    var isEnabled: Bool
    var playbackTarget: OldTarget?
}

private enum OldTarget: Codable, Equatable {
    case plexamp(host: String, port: Int)
    case macMediaKeys
}

@Suite struct PlaybackChoiceStorageTests {
    static let plexamp = PlaybackTarget.plexamp(host: "192.0.2.187", port: 32500)

    @Test func legacyRecordsDecodeAsChoices() throws {
        let old = [
            OldInputSetting(number: 1, name: "Pontus", isEnabled: true, playbackTarget: .plexamp(host: "192.0.2.187", port: 32500)),
            OldInputSetting(number: 11, name: nil, isEnabled: true, playbackTarget: .macMediaKeys),
            OldInputSetting(number: 3, name: nil, isEnabled: true, playbackTarget: nil),
        ]
        let decoded = try JSONDecoder().decode([InputSetting].self, from: JSONEncoder().encode(old))
        #expect(decoded.map(\.playback) == [.target(Self.plexamp), .target(.macMediaKeys), .automatic])
        let literal = Data(#"[{"number":4,"isEnabled":true,"playbackTarget":null}]"#.utf8)
        #expect(try JSONDecoder().decode([InputSetting].self, from: literal).map(\.playback) == [.automatic])
    }

    @Test func choicesRoundTrip() throws {
        let choices: [PlaybackChoice] = [.automatic, .noTarget, .target(Self.plexamp), .target(.macMediaKeys)]
        for choice in choices {
            let data = try JSONEncoder().encode(InputSetting(number: 5, playback: choice))
            #expect(try JSONDecoder().decode(InputSetting.self, from: data).playback == choice)
        }
        #expect(PlaybackChoice.noTarget != PlaybackChoice.automatic)
    }

    @Test func olderBuildReadsNewRecords() throws {
        let settings = [
            InputSetting(number: 1, name: "Pontus", playback: .target(Self.plexamp)),
            InputSetting(number: 2, isEnabled: false),
            InputSetting(number: 11, playback: .target(.macMediaKeys)),
            InputSetting(number: 12, name: "Streamer", playback: .noTarget),
        ]
        let old = try JSONDecoder().decode([OldInputSetting].self, from: JSONEncoder().encode(settings))
        #expect(old.count == 4)
        #expect(old.map(\.name) == ["Pontus", nil, nil, "Streamer"])
        #expect(old.map(\.isEnabled) == [true, false, true, true])
        #expect(old[0].playbackTarget == .plexamp(host: "192.0.2.187", port: 32500))
        #expect(old[2].playbackTarget == .macMediaKeys)
        #expect(old[1].playbackTarget == nil && old[3].playbackTarget == nil)
    }

    @Test func unknownChoiceKeepsTheInput() throws {
        let json = #"""
        [{"number":12,"name":"Streamer","isEnabled":false,"playback":{"choice":"target","target":{"futureKind":{"x":1}}}},
         {"number":5,"isEnabled":true,"playback":{"choice":"later"}}]
        """#
        let decoded = try JSONDecoder().decode([InputSetting].self, from: Data(json.utf8))
        #expect(decoded.map(\.number) == [12, 5])
        let bare = #"{"ampStreamer":{"descriptionURL":"http://192.0.2.10:38400/description.xml"}}"#
        #expect(try JSONDecoder().decode(PlaybackTarget.self, from: Data(bare.utf8))
            == .ampStreamer(descriptionURL: "http://192.0.2.10:38400/description.xml", airPlayInfoURL: nil))
        #expect(decoded[0].name == "Streamer" && decoded[0].isEnabled == false && decoded[0].playback == .automatic)
        #expect(decoded[1].playback == .automatic)
    }

    @Test func legacyKeyOnlyForLegacyKinds() throws {
        #expect(PlaybackTarget.Kind.legacyStorable == [.plexamp, .macMediaKeys])
        for kind in PlaybackTarget.Kind.allCases {
            let sample: PlaybackTarget
            switch kind {
            case .plexamp: sample = Self.plexamp
            case .macMediaKeys: sample = .macMediaKeys
            case .ampStreamer:
                sample = .ampStreamer(descriptionURL: "http://192.0.2.10:38400/description.xml", airPlayInfoURL: nil)
            }
            let data = try JSONEncoder().encode(InputSetting(number: 1, playback: .target(sample)))
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((object["playbackTarget"] != nil) == PlaybackTarget.Kind.legacyStorable.contains(kind), "\(kind)")
        }
    }

    @Test func catalogKeepsChoiceAndResolvesTarget() {
        let settings = [
            InputSetting(number: 1, playback: .target(Self.plexamp)),
            InputSetting(number: 12, playback: .noTarget),
        ]
        let items = InputCatalog.items(model: .h590, settings: settings)
        #expect(items[0].playbackTarget == Self.plexamp)
        #expect(items[11].playback == .noTarget && items[11].playbackTarget == nil)
        #expect(items[2].playback == .automatic && items[2].playbackTarget == nil)
    }

    @Test func editorFormMapsToChoice() {
        let choices: [PlaybackChoice] = [.automatic, .noTarget, .target(Self.plexamp), .target(.macMediaKeys)]
        for choice in choices { #expect(PlaybackChoiceForm(choice).choice == choice) }
        var form = PlaybackChoiceForm(.target(Self.plexamp))
        form.host = "  "
        #expect(form.choice == .noTarget)
        form.host = "192.0.2.187"
        form.port = "x"
        #expect(form.choice == .target(.plexamp(host: "192.0.2.187", port: 32500)))
        form.tag = "bogus"
        #expect(form.choice == .automatic)
    }

    static let h590Streamer = PlaybackTarget.ampStreamer(
        descriptionURL: "http://192.0.2.10:38400/description.xml", airPlayInfoURL: "http://192.0.2.10:7000/info")

    @Test func streamerSpecInputIsNetwork() throws {
        for row in ModelCapabilities.all {
            guard let streamer = row.streamer else { continue }
            #expect(streamer.input == row.model.inputNumber(named: "Network"), "\(row.modelID)")
        }
        #expect(ModelCapabilities.capabilities(for: "h590").streamer?.input == 12)
    }

    @Test func automaticResolvesTheAmpStreamer() {
        let h590 = ModelCapabilities.capabilities(for: "h590")
        #expect(h590.automaticTarget(input: 12, ampHost: "192.0.2.10") == Self.h590Streamer)
        #expect(h590.automaticTarget(input: 12, ampHost: "amp.local") == .ampStreamer(
            descriptionURL: "http://amp.local:38400/description.xml", airPlayInfoURL: "http://amp.local:7000/info"))
    }

    @Test func automaticOmitsInfoOnLoopback() {
        let h590 = ModelCapabilities.capabilities(for: "h590")
        let hosts = ["127.0.0.1", "localhost", "::1", "0.0.0.0", "localhost.", "::ffff:127.0.0.1", "[::ffff:127.0.0.1]",
                     "0:0:0:0:0:0:0:1", "0000:0000:0000:0000:0000:0000:0000:0001", "::0001", "127.1.2.3"]
        for host in hosts {
            let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let shown = bare.contains(":") ? "[\(bare)]" : bare
            #expect(h590.automaticTarget(input: 12, ampHost: host)
                == .ampStreamer(descriptionURL: "http://\(shown):38400/description.xml", airPlayInfoURL: nil), "\(host)")
        }
        for host in ["192.0.2.10", "::ffff:192.0.2.10", "2001:db8::1", "127.evil.example"] {
            guard case .ampStreamer(_, let info)? = h590.automaticTarget(input: 12, ampHost: host) else {
                Issue.record("no target for \(host)")
                continue
            }
            #expect(info != nil, "\(host)")
        }
    }

    @Test func automaticIsNilWithoutAStreamer() {
        let h590 = ModelCapabilities.capabilities(for: "h590")
        #expect(h590.automaticTarget(input: 1, ampHost: "192.0.2.10") == nil)
        #expect(h590.automaticTarget(input: 12, ampHost: nil) == nil)
        #expect(h590.automaticTarget(input: 12, ampHost: "  ") == nil)
        for row in ModelCapabilities.all where row.streamer == nil {
            let network = row.model.inputNumber(named: "Network") ?? 12
            #expect(row.automaticTarget(input: network, ampHost: "192.0.2.10") == nil, "\(row.modelID)")
        }
        let x = Self.h590Streamer
        #expect(PlaybackChoice.noTarget.resolved(automatic: x) == nil)
        #expect(PlaybackChoice.target(Self.plexamp).resolved(automatic: x) == Self.plexamp)
        #expect(PlaybackChoice.automatic.resolved(automatic: x) == x)
    }

    @Test func ampStreamerFormMapsToChoice() {
        let d = "http://192.0.2.10:38400/description.xml"
        for info in [nil, "http://192.0.2.10:7000/info"] {
            let c = PlaybackChoice.target(.ampStreamer(descriptionURL: d, airPlayInfoURL: info))
            #expect(PlaybackChoiceForm(c).choice == c)
        }
        var form = PlaybackChoiceForm(.target(.ampStreamer(descriptionURL: d, airPlayInfoURL: nil)))
        form.descriptionURL = "  "
        #expect(form.choice == .noTarget)
        form.descriptionURL = "ftp://192.0.2.10/x"
        #expect(form.choice == .noTarget)
        form.descriptionURL = d
        form.airPlayInfoURL = "x y"
        #expect(form.choice == .target(.ampStreamer(descriptionURL: d, airPlayInfoURL: nil)))
        form.descriptionURL = "http://user:pw@192.0.2.10:38400/description.xml"
        #expect(form.choice == .noTarget)
        form.descriptionURL = "HTTP://192.0.2.10:38400/description.xml"
        form.airPlayInfoURL = "http://u@192.0.2.10:7000/info"
        #expect(form.choice == .target(.ampStreamer(descriptionURL: d, airPlayInfoURL: nil)))
    }
}
