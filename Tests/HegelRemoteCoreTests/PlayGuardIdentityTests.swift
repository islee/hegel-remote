import Foundation
import HegelFakeAmp
import HegelProtocol
@testable import HegelRemoteCore
import Testing

extension PlayGuardTests {
    @Test func rendererModelNameMatchIsData() throws {
        let names = try #require(ModelCapabilities.exactMatch(AmpModel.h590.id)?.streamer).rendererModelNames
        #expect(names == ["H590"])
        let policy = PlayPolicy(behaviour: .followsAtSet, streamerInput: 12, rendererModelNames: names, ceiling: 70,
                                allowUnmeasured: false, latched: false)
        #expect(policy.acceptsRenderer(modelName: "H590"))
        #expect(policy.acceptsRenderer(modelName: " H590\n"))
        for bad: String? in ["H390", "h590", "", nil, "H590 Streamer"] {
            #expect(!policy.acceptsRenderer(modelName: bad), "\(bad ?? "nil")")
        }
        var empty = policy
        empty.rendererModelNames = []
        #expect(!empty.acceptsRenderer(modelName: "H590"))

        let d = makeDefaults()
        let settings = SettingsStore(defaults: d)
        settings.ampAddress = AmpAddress(host: "127.0.0.1", modelID: AmpModel.h590.id, modelSource: .userChosen)
        #expect(settings.streamerPlayPolicy(allowUnmeasured: true).rendererModelNames == ["H590"])
        settings.ampAddress = AmpAddress(host: "127.0.0.1", modelID: AmpModel.h590.id, modelSource: .assumed)
        #expect(settings.streamerPlayPolicy(allowUnmeasured: true).rendererModelNames.isEmpty)
        settings.ampAddress = AmpAddress(host: "127.0.0.1", modelID: AmpModel.h390.id, modelSource: .userChosen)
        #expect(settings.streamerPlayPolicy(allowUnmeasured: true).rendererModelNames.isEmpty)
    }

    @Test(arguments: ["H390", "h590", "", nil] as [String?])
    func unconfirmedRendererRefusesBeforeAnySet(name: String?) async throws {
        try await withRig({ $0.modelName = name }) { rig in
            rig.prepare(volume: 15, input: 1)
            let before = rig.renderer.descriptionFetches
            #expect(await rig.start() == .refused(.rendererUnconfirmed))
            #expect(rig.writes.isEmpty)
            #expect(rig.ampSets.isEmpty)
            #expect(rig.renderer.descriptionFetches == before + 1)
            #expect(rig.settings.streamerPlayLatch == nil)
        }
    }

    @Test func rendererModelIsReadAtEveryStart() async throws {
        try await withRig(declaredWrites: Self.pushWrites) { rig in
            rig.prepare()
            #expect(await rig.start() == .played)
            let written = rig.writes.count
            rig.renderer.setModelName("H390")
            #expect(await rig.start() == .refused(.rendererUnconfirmed))
            #expect(rig.writes.count == written)
            rig.renderer.setModelName("H590")
            rig.prepare()
            #expect(await rig.start() == .played)
            #expect(rig.renderer.descriptionFetches >= 3)
        }
    }

    @Test func unreachableRendererRefusesBeforeAnySet() async throws {
        try await withRig { rig in
            rig.prepare(volume: 15, input: 1)
            let dead = RendererTransport(descriptionURL: URL(string: "http://127.0.0.1:9/description.xml")!)
            let target = PlayTarget(transport: dead, amp: rig.settings.ampAddress!,
                                    policy: rig.settings.streamerPlayPolicy(allowUnmeasured: true))
            #expect(await rig.playGuard.start(.push(uri: PlayGuardTests.own, metadata: ""), target: target)
                    == .refused(.rendererUnconfirmed))
            #expect(rig.ampSets.isEmpty)
            #expect(rig.writes.isEmpty)
        }
    }
}
