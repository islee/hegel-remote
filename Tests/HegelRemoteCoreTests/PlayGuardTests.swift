import Foundation
import HegelClient
import HegelFakeAmp
import HegelProtocol
@testable import HegelRemoteCore
import HegelStreamer
import Testing

/// The streamer play guard (WS4) against FakeAmp + FakeRenderer on loopback. Every rig is strict: the renderer records
/// any write the case did not declare, and `withRig` fails the case on it. Each case also asserts the exact write
/// sequence with its arguments from the shared EventLog. Case numbers are the stage-1 plan's WS4 cases.
@Suite(.serialized) @MainActor struct PlayGuardTests {
    nonisolated static let own = "http://127.0.0.1:9/own.flac"
    nonisolated static let other = "http://127.0.0.1:9/other.flac"
    nonisolated static let foreign = "http://127.0.0.1:9/foreign.flac"
    nonisolated static let test = PlayTiming(freshRead: .seconds(1), playingCap: .milliseconds(800), postPlayingWatch: .milliseconds(300),
                                 postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))

    static func sv(_ v: Int) -> String { "SetVolume InstanceID=0 Channel=Master DesiredVolume=\(v)" }
    static func setURI(_ uri: String = own) -> String { "SetAVTransportURI InstanceID=0 CurrentURI=\(uri) CurrentURIMetaData=" }
    nonisolated static let play = "Play InstanceID=0 Speed=1"
    nonisolated static let stop = "Stop InstanceID=0"
    nonisolated static let pause = "Pause InstanceID=0"

    @MainActor struct Rig {
        let amp: FakeAmp
        let renderer: FakeRenderer
        let transport: RendererTransport
        let controller: AmpController
        let defaults: UserDefaults

        var events: EventLog { amp.events }
        var settings: SettingsStore { controller.settings }
        var playGuard: PlayGuard { controller.playGuard }

        func start(_ request: PlayRequest = .push(uri: PlayGuardTests.own, metadata: ""), allow: Bool = true,
                   policy: PlayPolicy? = nil) async -> PlayOutcome {
            let p = policy ?? settings.streamerPlayPolicy(allowUnmeasured: allow)
            let address = settings.ampAddress!
            return await playGuard.start(request, target: PlayTarget(transport: transport, amp: address, policy: p))
        }

        /// Renderer writes in arrival order, as `<Action> <Name>=<value>...` (reads left out).
        var writes: [String] {
            events.entries.filter { $0.source == .renderer && $0.kind == .received }.map(\.text)
                .filter { !$0.hasPrefix("Get") && !$0.hasPrefix("Browse") }
        }

        /// Packets the amp received that set something (queries and the controller keepalive `-r.` left out).
        var ampSets: [String] { events.entries.filter { $0.source == .amp && $0.kind == .received && !$0.text.hasSuffix("?") && !$0.text.hasPrefix("-r.") }.map(\.text) }

        func count(_ source: EventLog.Source, _ kind: EventLog.Kind, _ text: String) -> Int {
            events.entries.filter { $0.source == source && $0.kind == kind && $0.text == text }.count
        }

        /// Sets the amp's state from the front panel, then clears the log so cases assert on the guard's traffic only.
        func prepare(volume: Int = 15, input: Int = 12, power: Bool = true, mute: Bool = false) {
            amp.frontPanel(volume: volume)
            if amp.snapshot.input != input { amp.frontPanel(input: input) }
            if amp.snapshot.power != power { amp.frontPanel(power: power) }
            if amp.snapshot.mute != mute { amp.frontPanel(mute: mute) }
            events.clear()
        }

        /// A write sent by another control point (a hand-written envelope, never the app's composer).
        func foreignPost(_ kind: String, _ action: String, _ args: [(String, String)]) async throws {
            let service = try #require(try await transport.reader.description().service(kind))
            let inner = args.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
            let xml = "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>"
                + "<u:\(action) xmlns:u=\"\(service.serviceType)\">\(inner)</u:\(action)></s:Body></s:Envelope>"
            var request = URLRequest(url: service.controlURL)
            request.httpMethod = "POST"
            request.setValue("\"\(service.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
            request.httpBody = Data(xml.utf8)
            let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }
    }

    /// The one rig helper: strict by default (`declaredWrites` empty), and the strict check runs here, never by hand.
    func withRig(declaredWrites: Set<String> = [], timing: PlayTiming = PlayGuardTests.test,
                 _ configure: (inout FakeRenderer.Options) -> Void = { _ in },
                 _ body: (Rig) async throws -> Void) async throws {
        let amp = try await FakeAmp.start()
        var options = FakeRenderer.Options()
        options.declaredWrites = declaredWrites
        configure(&options)
        let renderer = try await FakeRenderer.start(amp: amp, options: options)
        let defaults = makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.ampAddress = AmpAddress(host: "127.0.0.1", port: amp.port, modelID: AmpModel.h590.id,
                                              modelSource: .userChosen)
        let controller = AmpController(settings: settings, makeClient: AmpControllerTests.makeClient, playTiming: timing)
        let rig = Rig(amp: amp, renderer: renderer, transport: RendererTransport(descriptionURL: renderer.descriptionURL),
                      controller: controller, defaults: defaults)
        var failure: Error?
        do { try await body(rig) } catch { failure = error }
        controller.disconnect()
        renderer.stop()
        amp.stop()
        #expect(renderer.undeclared.isEmpty, "strict renderer: undeclared \(renderer.undeclared)")
        if let failure { throw failure }
    }

    nonisolated static let pushWrites: Set<String> = ["SetVolume", "SetAVTransportURI", "Play"]

    func eventually(_ timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Case 1's order: the guard's baseline `-v.?` reply < SetVolume(v) < GetVolume == v < SetAVTransportURI < IP re-read
    /// == v < Play, and no amp `-v` value other than v from the sync on.
    func expectSyncOrder(_ rig: Rig, v: Int, setURI: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) {
        let e = rig.events.entries
        func first(after start: Int, _ p: (EventLog.Entry) -> Bool) -> Int? { e.indices.dropFirst(start + 1).first { p(e[$0]) } }
        let queries = e.indices.filter { e[$0].source == .amp && e[$0].kind == .received && e[$0].text == "-v.?" }
        let sync = first(after: -1) { $0.source == .renderer && $0.kind == .received && $0.text == Self.sv(v) }
        let baselineReply = sync.flatMap { s in e.indices.prefix(s).last { e[$0].source == .amp && e[$0].kind == .sent && e[$0].text == "-v.\(v)" } }
        let readBack = sync.flatMap { first(after: $0) { $0.source == .renderer && $0.kind == .sent && $0.text == "GetVolumeResponse CurrentVolume=\(v)" } }
        let load = readBack.flatMap { r in setURI ? first(after: r) { $0.source == .renderer && $0.kind == .received && $0.text.hasPrefix("SetAVTransportURI") } : r }
        let reread = load.flatMap { first(after: $0) { $0.source == .amp && $0.kind == .received && $0.text == "-v.?" } }
        let rereadReply = reread.flatMap { first(after: $0) { $0.source == .amp && $0.kind == .sent && $0.text.hasPrefix("-v.") } }
        let playAt = rereadReply.flatMap { first(after: $0) { $0.source == .renderer && $0.kind == .received && $0.text == Self.play } }
        #expect(queries.count >= 3, "connect, baseline and re-read queries", sourceLocation: sourceLocation)
        #expect(baselineReply != nil && (baselineReply ?? 0) > (queries.dropFirst().first ?? Int.max),
                "baseline reply after the guard's own query", sourceLocation: sourceLocation)
        #expect(sync != nil && readBack != nil && load != nil && reread != nil && playAt != nil,
                "order: baseline < SetVolume(\(v)) < GetVolume == \(v) < load < re-read < Play", sourceLocation: sourceLocation)
        if let rereadReply { #expect(e[rereadReply].text == "-v.\(v)", "re-read == v", sourceLocation: sourceLocation) }
        let moves = e.indices.dropFirst(sync ?? 0).filter { e[$0].source == .amp && e[$0].kind == .changed && e[$0].text.contains("-v.") && !e[$0].text.hasSuffix("-v.\(v)") }
        #expect(moves.isEmpty, "amp -v changes in the window: \(moves.map { e[$0].text })", sourceLocation: sourceLocation)
    }

    // MARK: Case 1, 2, 10: the happy path keeps the amp where it was

    enum Mode: String, CaseIterable, Sendable { case inert, followsAtPlay, followsAtPlaying, followsAtPlayingDelayed, followsAtSet }

    @Test(arguments: Mode.allCases) func case01HappyPath(_ mode: Mode) async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(2), postPlayingWatch: .milliseconds(300),
                                postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites, timing: timing, { o in
            o.initialVolume = 20
            switch mode {
            case .inert: o.volumeMode = .inert
            case .followsAtPlay: o.volumeMode = .followsAtPlay
            case .followsAtPlaying: o.volumeMode = .followsAtPlaying
            case .followsAtPlayingDelayed: o.volumeMode = .followsAtPlaying; o.playingDelay = 1
            case .followsAtSet: o.volumeMode = .followsAtSet
            }
        }) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.start() == .played)
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play])
            expectSyncOrder(rig, v: 15)
            #expect(rig.amp.snapshot.volume == 15)
            #expect(rig.renderer.transportState == "PLAYING")
            #expect(rig.ampSets.isEmpty)
        }
    }

    @Test func case02StaleHigherPresetDoesNotMoveAmp() async throws {
        for delayed in [false, true] {
            let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(2), postPlayingWatch: .milliseconds(300),
                                    postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
            try await withRig(declaredWrites: Self.pushWrites, timing: timing, { o in
                o.initialVolume = 20
                o.volumeMode = delayed ? .followsAtPlaying : .followsAtPlay
                o.playingDelay = delayed ? 1 : 0
            }) { rig in
                rig.prepare(volume: 15)
                #expect(await rig.start() == .played)
                #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play])
                expectSyncOrder(rig, v: 15)
                #expect(rig.renderer.transportState == "PLAYING")
                #expect(rig.amp.snapshot.volume == 15)
            }
        }
    }

    @Test func case10StartsOnSetURIAmpNeverLeavesV() async throws {
        for mode in [FakeRenderer.VolumeMode.followsAtPlay, .followsAtPlaying] {
            try await withRig(declaredWrites: Self.pushWrites, { o in
                o.initialVolume = 20
                o.volumeMode = mode
                o.startsOnSetURI = true
                o.playingDelay = mode == .followsAtPlaying ? 0.3 : 0
            }) { rig in
                rig.prepare(volume: 15)
                #expect(await rig.start() == .played)
                #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play])
                expectSyncOrder(rig, v: 15)
                #expect(rig.amp.snapshot.volume == 15)
            }
        }
    }

    // MARK: Case 3-9: moves around the Play

    @Test func case03FollowsAtSetWithOffsetLatchesBeforePlay() async throws {
        try await withRig(declaredWrites: ["SetVolume"], { o in
            o.volumeMode = .followsAtSet
            o.volumeOffset = 5
        }) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15)])
            #expect(rig.ampSets == ["-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
            #expect(rig.settings.streamerPlayLatch == .volumeUp)
        }
    }

    @Test func case04KnobDownAfterSetVolumeUsesTheMinimum() async throws {
        try await withRig(declaredWrites: Self.pushWrites) { rig in
            rig.prepare(volume: 15)
            let fired = HookCounter()
            rig.renderer.setOnAction { [amp = rig.amp] call in
                if call.action == "SetVolume", fired.bump() == 1 { amp.frontPanel(volume: 12) }
            }
            #expect(await rig.start() == .played)
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.sv(12), Self.play])
            let sent = rig.writes.compactMap { $0.split(separator: "=").last.flatMap { Int($0) } }
            #expect(sent.allSatisfy { $0 <= 15 })
            #expect(rig.amp.snapshot.volume == 12)
            #expect(rig.ampSets.isEmpty)
        }
    }

    @Test func case05AmpStoppedOrSilentSendsNothing() async throws {
        try await withRig { rig in
            rig.prepare(volume: 15)
            rig.amp.stop()
            #expect(await rig.start() == .refused(.ampUnreachable))
            #expect(rig.writes.isEmpty)
        }
        try await withRig { rig in
            rig.prepare(volume: 15)
            let silent = AmpAddress(host: "127.0.0.1", port: rig.renderer.port)
            let policy = rig.settings.streamerPlayPolicy(allowUnmeasured: true)
            let started = ContinuousClock.now
            let outcome = await rig.playGuard.start(.push(uri: Self.own, metadata: ""),
                                                    target: PlayTarget(transport: rig.transport, amp: silent, policy: policy))
            #expect(outcome == .refused(.ampUnreachable))
            #expect(ContinuousClock.now - started >= .seconds(1))
            #expect(rig.writes.isEmpty)
        }
    }

    @Test func case06JumpAfterPlayRestoresOnceStopsAndLatches() async throws {
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"])) { rig in
            rig.prepare(volume: 15)
            rig.renderer.setOnAction { [amp = rig.amp] call in if call.action == "Play" { amp.frontPanel(volume: 21) } }
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.ampSets == ["-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
            #expect(SettingsStore(defaults: rig.defaults).streamerPlayLatch == .volumeUp)
            #expect(rig.settings.lastOwnStreamURI == nil)
            rig.events.clear()
            #expect(await rig.start() == .refused(.latched))
            #expect(rig.writes.isEmpty)
        }
    }

    @Test func case07KnobDownInTheWindowIsLeftAlone() async throws {
        try await withRig(declaredWrites: Self.pushWrites) { rig in
            rig.prepare(volume: 15)
            rig.renderer.setOnAction { [amp = rig.amp] call in if call.action == "Play" { amp.frontPanel(volume: 11) } }
            #expect(await rig.start() == .played)
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play])
            #expect(rig.ampSets.isEmpty)
            #expect(rig.amp.snapshot.volume == 11)
            #expect(rig.settings.streamerPlayLatch == nil)
        }
    }

    @Test func case08ResumeRunsTheSequenceWithoutLoading() async throws {
        try await withRig(declaredWrites: Self.pushWrites.union(["Pause"]), { o in
            o.volumeMode = .followsAtPlaying
            o.initialVolume = 20
        }) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.start() == .played)
            try await rig.transport.pause()
            rig.amp.frontPanel(volume: 10)
            rig.events.clear()
            #expect(await rig.start(.resume) == .played)
            #expect(rig.writes == [Self.sv(10), Self.play])
            expectSyncOrder(rig, v: 10, setURI: false)
            #expect(rig.amp.snapshot.volume == 10)
            #expect(rig.ampSets.isEmpty)
        }
    }

    @Test func case09UnmuteInTheWindowIsRestoredAndLatched() async throws {
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"])) { rig in
            rig.prepare(volume: 15, mute: true)
            rig.renderer.setOnAction { [amp = rig.amp] call in if call.action == "Play" { amp.frontPanel(mute: false) } }
            #expect(await rig.start() == .latched(.unmuted))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.ampSets == ["-m.1"])
            #expect(rig.amp.snapshot.mute)
            #expect(rig.settings.streamerPlayLatch == .unmuted)
        }
    }

    // MARK: Case 11-16: who may start, notes, serialisation

    @Test func case11AdvanceNeverSwitchesOrPowersOn() async throws {
        for (input, power) in [(3, true), (12, false)] {
            try await withRig { rig in
                rig.prepare(volume: 15, input: input, power: power)
                #expect(await rig.start(.advance(uri: Self.other, metadata: "")) == .refused(.notOnStreamer))
                #expect(rig.writes.isEmpty)
                #expect(rig.ampSets.isEmpty)
            }
        }
    }

    enum NoteSource: CaseIterable, Sendable { case setVolume, performAction, customButton }

    @Test(arguments: NoteSource.allCases) func case12NotedAppVolumeIsNotRestored(_ source: NoteSource) async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(2), postPlayingWatch: .milliseconds(800),
                                postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites, timing: timing, { o in
            o.volumeMode = .inert
            o.playingDelay = 0.3
        }) { rig in
            rig.prepare(volume: 15)
            rig.controller.connect()
            #expect(await eventually { rig.controller.isConnected && rig.controller.amp.volume == 15 })
            rig.events.clear()
            let run = Task { await rig.start() }
            #expect(await eventually { rig.writes.contains(Self.play) })
            switch source {
            case .setVolume: rig.controller.setVolume(18)
            case .performAction: rig.controller.perform(.setVolume(18))
            case .customButton: rig.controller.run(CustomButton(label: "Up", actions: [.amp(.setVolume(18))]))
            }
            #expect(await run.value == .played)
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play])
            #expect(rig.amp.snapshot.volume == 18)
            #expect(rig.ampSets == ["-v.18"])
            #expect(rig.settings.streamerPlayLatch == nil)
        }
    }

    @Test func case13NoteFromAnEarlierWindowDoesNotCarryOver() async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(2), postPlayingWatch: .milliseconds(500),
                                postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"]), timing: timing) { rig in
            rig.prepare(volume: 15)
            let first = Task { await rig.start() }
            #expect(await eventually { rig.writes.contains(Self.play) })
            await rig.playGuard.noteAppVolume(20)
            #expect(await first.value == .played)
            await rig.playGuard.noteAppVolume(20)
            rig.events.clear()
            rig.renderer.setOnAction { [amp = rig.amp] call in if call.action == "Play" { amp.frontPanel(volume: 20) } }
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.ampSets == ["-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
        }
    }

    @Test func case14RefusedBeforeAnyWrite() async throws {
        try await withRig { rig in
            rig.prepare(volume: 15)
            rig.settings.streamerPlayLatch = .volumeUp
            #expect(await rig.start() == .refused(.latched))
            rig.settings.streamerPlayLatch = nil
            var unmeasured = rig.settings.streamerPlayPolicy(allowUnmeasured: false)
            unmeasured.behaviour = .unmeasured
            #expect(await rig.start(policy: unmeasured) == .refused(.unmeasured))
            var unsafe = rig.settings.streamerPlayPolicy(allowUnmeasured: true)
            unsafe.behaviour = .unsafe
            #expect(await rig.start(policy: unsafe) == .refused(.unsafe))
            #expect(rig.writes.isEmpty)
            #expect(rig.amp.receivedPackets.isEmpty, "no IP session was opened")
        }
    }

    @Test func doneItem6ToggleOffPushLogsNoWrite() async throws {
        try await withRig { rig in
            rig.prepare(volume: 15)
            rig.defaults.set(true, forKey: "allowStreamerPlay")
            let controller = AmpController(settings: SettingsStore(defaults: rig.defaults))
            #expect(controller.allowStreamerPlay == false)
            var unmeasured = rig.settings.streamerPlayPolicy(allowUnmeasured: controller.allowStreamerPlay)
            unmeasured.behaviour = .unmeasured
            #expect(await rig.start(policy: unmeasured) == .refused(.unmeasured))
            controller.settings.ampAddress = AmpAddress(host: "127.0.0.1", port: rig.amp.port)
            #expect(await controller.startStreamerPlay(.push(uri: Self.own, metadata: "")) == .refused(.modelAssumed))
            #expect(rig.writes.isEmpty)
            #expect(rig.events.entries.isEmpty)
        }
    }

    @Test func h590RowIsMeasuredFollowsAtSet() async throws {
        #expect(ModelCapabilities.exactMatch("h590")?.streamer?.playVolume == .followsAtSet)
        try await withRig(declaredWrites: Self.pushWrites, { o in o.volumeMode = .followsAtSet }) { rig in
            rig.prepare(volume: 15)
            #expect(rig.settings.streamerPlayMode == .measured)
            #expect(rig.settings.streamerPlayMode.showsSessionSwitch == false)
            #expect(rig.controller.allowStreamerPlay == false)
            let policy = rig.settings.streamerPlayPolicy(allowUnmeasured: false)
            #expect(policy.behaviour == .followsAtSet)
            #expect(await rig.start(allow: false) == .played)
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play])
            #expect(rig.amp.snapshot.volume == 15)
            #expect(rig.ampSets.isEmpty)
        }
    }

    @Test func case15ForeignResumeExcursionPausesNeverStops() async throws {
        try await withRig(declaredWrites: ["SetAVTransportURI", "Play", "Pause", "SetVolume"], { o in
            o.volumeMode = .followsAtPlay
            o.volumeOffset = 5
        }) { rig in
            try await rig.foreignPost("AVTransport", "SetAVTransportURI",
                                      [("InstanceID", "0"), ("CurrentURI", Self.foreign), ("CurrentURIMetaData", "")])
            try await rig.foreignPost("AVTransport", "Play", [("InstanceID", "0"), ("Speed", "1")])
            try await rig.foreignPost("AVTransport", "Pause", [("InstanceID", "0")])
            rig.prepare(volume: 15)
            #expect(await rig.start(.resume) == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.play, Self.pause])
            #expect(rig.ampSets == ["-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
            #expect(rig.renderer.currentURI == Self.foreign)
        }
    }

    @Test func case16ConcurrentStartsDoNotInterleave() async throws {
        try await withRig(declaredWrites: Self.pushWrites) { rig in
            rig.prepare(volume: 15)
            async let a = rig.start(.push(uri: Self.own, metadata: ""))
            async let b = rig.start(.push(uri: Self.other, metadata: ""))
            let (ra, rb) = await (a, b)
            #expect(ra == .played && rb == .played)
            let w = rig.writes
            #expect(w.count == 6)
            #expect(w == [Self.sv(15), Self.setURI(Self.own), Self.play, Self.sv(15), Self.setURI(Self.other), Self.play]
                    || w == [Self.sv(15), Self.setURI(Self.other), Self.play, Self.sv(15), Self.setURI(Self.own), Self.play])
        }
    }

    // MARK: Case 17-24: C1-C3, C7, C10 and the late moves

    @Test func case17InputSelectMoveBeforeTheReadIsCaught() async throws {
        try await withRig({ o in
            o.volumeMode = .followsAtInputSelect
            o.initialVolume = 25
        }) { rig in
            rig.prepare(volume: 15, input: 3)
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes.isEmpty)
            let e = rig.events.entries
            let moved = e.firstIndex { $0.source == .amp && $0.kind == .changed && $0.text == "streamer -v.25" }
            let switched = e.firstIndex { $0.source == .amp && $0.kind == .received && $0.text == "-i.12" }
            let second = switched.flatMap { s in e.indices.dropFirst(s + 1).first { e[$0].source == .amp && e[$0].kind == .received && e[$0].text == "-v.?" } }
            #expect(moved != nil && switched != nil && moved! > switched! && (second == nil || moved! < second!),
                    "premise: the move lands after -i.12 and before any second -v.? of the guard")
            #expect(rig.ampSets == ["-i.12", "-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
        }
    }

    @Test func case17LaggedInputSelectMoveIsCaughtByTheWatch() async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(2), postPlayingWatch: .milliseconds(1500),
                                postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"]), timing: timing, { o in
            o.volumeMode = .followsAtInputSelect
            o.initialVolume = 25
            o.moveLag = 1
            o.volumeOffset = 5
        }) { rig in
            rig.prepare(volume: 15, input: 3)
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.ampSets == ["-i.12", "-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
        }
    }

    @Test func case18AboveTheCeilingIsRefused() async throws {
        try await withRig { rig in
            rig.prepare(volume: 75)
            #expect(rig.settings.maxStreamerPlayVolume == 70)
            #expect(await rig.start() == .refused(.aboveCeiling))
            rig.settings.maxStreamerPlayVolume = 60
            rig.amp.frontPanel(volume: 65)
            #expect(await rig.start() == .refused(.aboveCeiling))
            #expect(rig.writes.isEmpty)
            #expect(rig.ampSets.isEmpty)
        }
    }

    @Test func case18LaunchArgumentDoesNotRaiseTheCeiling() {
        let defaults = makeDefaults()
        defaults.set(100, forKey: "maxStreamerPlayVolume")
        let settings = SettingsStore(defaults: defaults)
        #expect(settings.maxStreamerPlayVolume == 70)
        settings.maxStreamerPlayVolume = 150
        #expect(SettingsStore(defaults: defaults).maxStreamerPlayVolume == 100)
    }

    @Test func case19RereadDiffersTwiceStopsOwn() async throws {
        try await withRig(declaredWrites: ["SetVolume", "SetAVTransportURI", "Stop"], { o in o.startsOnSetURI = true }) { rig in
            rig.prepare(volume: 15)
            let volumes = HookCounter()
            rig.renderer.setOnAction { [amp = rig.amp] call in
                if call.action == "SetAVTransportURI" { amp.frontPanel(volume: 12) }
                if call.action == "SetVolume", volumes.bump() == 2 { amp.frontPanel(volume: 9) }
            }
            #expect(await rig.start() == .refused(.volumeMoved))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.sv(12), Self.stop])
            #expect(rig.renderer.transportState == "STOPPED")
            #expect(rig.settings.streamerPlayLatch == nil)
        }
    }

    @Test func case20PlayingCapExpiryStopsOwnWithoutLatch() async throws {
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"]), { o in
            o.volumeMode = .followsAtPlaying
            o.volumeOffset = 5
            o.playingDelay = 1.2
        }) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.start() == .refused(.neverPlaying))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.settings.streamerPlayLatch == nil)
            try await Task.sleep(for: .milliseconds(800))
            #expect(rig.amp.snapshot.volume == 15)
            #expect(rig.renderer.transportState == "STOPPED")
        }
    }

    @Test func case21UnknownModelIsUnmeasuredWithNoStreamer() async throws {
        let measured = ModelCapabilities.all.map { row in
            guard let s = row.streamer else { return row }
            return ModelCapabilities(modelID: row.modelID, controls: row.controls, volumeRange: row.volumeRange, support: row.support,
                                     notes: row.notes, streamer: StreamerSpec(input: s.input, descriptionPort: s.descriptionPort,
                                                                              descriptionPath: s.descriptionPath,
                                                                              airPlayInfoPort: s.airPlayInfoPort, playVolume: .inert))
        }
        #expect(ModelCapabilities.exactMatch("h590", in: measured)?.streamer?.playVolume == .inert)
        #expect(ModelCapabilities.exactMatch("h599", in: measured) == nil)
        #expect(ModelCapabilities.capabilities(for: "h599").modelID == "h590", "the fallback is in effect")
        try await withRig { rig in
            rig.prepare(volume: 15)
            rig.settings.ampAddress = AmpAddress(host: "127.0.0.1", port: rig.amp.port, modelID: "h599", modelSource: .userChosen)
            #expect(rig.settings.capabilities.streamer != nil)
            let policy = rig.settings.streamerPlayPolicy(allowUnmeasured: true)
            #expect(policy.behaviour == .unmeasured && policy.streamerInput == nil)
            #expect(await rig.start() == .refused(.noStreamer))
            #expect(await rig.start(allow: false) == .refused(.unmeasured))
            rig.controller.allowStreamerPlay = true
            #expect(await rig.controller.startStreamerPlay(.push(uri: Self.own, metadata: "")) == .refused(.noStreamer))
            #expect(rig.writes.isEmpty)
            #expect(rig.amp.receivedPackets.isEmpty)
        }
    }

    @Test func case21bAssumedModelGetsNoStreamerPolicy() async throws {
        try await withRig { rig in
            rig.prepare(volume: 15)
            rig.settings.ampAddress = AmpAddress(host: "127.0.0.1", port: rig.amp.port)
            #expect(rig.settings.capabilities.modelID == "h590")
            let policy = rig.settings.streamerPlayPolicy(allowUnmeasured: true)
            #expect(policy.behaviour == .unmeasured && policy.streamerInput == nil)
            #expect(await rig.start() == .refused(.noStreamer))
            rig.controller.allowStreamerPlay = true
            #expect(await rig.controller.startStreamerPlay(.push(uri: Self.own, metadata: "")) == .refused(.modelAssumed))
            #expect(rig.writes.isEmpty)
            #expect(rig.amp.receivedPackets.isEmpty)
            rig.settings.setModel("h590")
            #expect(rig.settings.streamerPlayPolicy(allowUnmeasured: true).streamerInput == 12)
        }
    }

    @Test func case22StandbyPowersOnAndStops() async throws {
        try await withRig { rig in
            rig.prepare(volume: 15, power: false)
            #expect(await rig.start() == .refused(.ampStarting))
            #expect(rig.writes.isEmpty)
            #expect(rig.ampSets == ["-p.1"])
            let readBack = await eventually {
                let received = rig.events.entries.filter { $0.source == .amp && $0.kind == .received }.map(\.text)
                guard let on = received.firstIndex(of: "-p.1") else { return false }
                return received.dropFirst(on + 1).contains("-p.?")
            }
            #expect(readBack, "power read back")
            #expect(rig.amp.snapshot.power)
            #expect(rig.settings.streamerPlayLatch == nil)
        }
    }

    @Test(arguments: [false, true]) func case23ExcursionAfterPlayingIsSeen(_ lagged: Bool) async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .milliseconds(800), postPlayingWatch: .milliseconds(600),
                                postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"]), timing: timing, { o in
            o.volumeMode = .followsAtPlaying
            o.volumeOffset = 5
            o.playingDelay = 0.7
            o.moveLag = lagged ? 0.35 : 0
        }) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.ampSets == ["-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
        }
    }

    @Test func case24aSecondMoveAfterStopIsRestored() async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(1), postPlayingWatch: .milliseconds(800),
                                postStopWatch: .milliseconds(800), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"]), timing: timing, { o in
            o.volumeMode = .followsAtPlay
            o.startsOnSetURI = true
            o.moveLag = 0.4
            o.volumeOffset = 5
        }) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            let e = rig.events.entries
            let stopAt = try #require(e.firstIndex { $0.source == .renderer && $0.kind == .received && $0.text == Self.stop })
            let lateMoves = e.dropFirst(stopAt).filter { $0.source == .amp && $0.kind == .changed && $0.text == "streamer -v.20" }
            let moves = e.filter { $0.source == .amp && $0.kind == .changed && $0.text == "streamer -v.20" }
            #expect(moves.count == 2, "premise: two lagged moves")
            #expect(lateMoves.count == 1, "the second move lands after Stop")
            #expect(rig.ampSets == ["-v.15", "-v.15"], "one restore in the window, one after the stop")
            #expect(rig.amp.snapshot.volume == 15)
            #expect(rig.settings.streamerPlayLatch == .volumeUp)
        }
    }

    @Test func case24cJumpDuringTheStopIsRestored() async throws {
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"])) { rig in
            rig.prepare(volume: 15)
            rig.renderer.setOnAction { [amp = rig.amp] call in
                if call.action == "Play" { amp.frontPanel(volume: 21) }
                if call.action == "Stop" { amp.frontPanel(volume: 22) }
            }
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.ampSets == ["-v.15", "-v.15"], "one restore in the window, one for the move during the stop")
            #expect(rig.amp.snapshot.volume == 15)
        }
    }

    @Test func case24bMoveAfterNeverPlayingIsRestored() async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .milliseconds(800), postPlayingWatch: .milliseconds(300),
                                postStopWatch: .milliseconds(800), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"]), timing: timing, { o in
            o.volumeMode = .followsAtPlay
            o.playingDelay = 3
            o.moveLag = 1.1
            o.volumeOffset = 5
        }) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.start() == .latched(.volumeUp))
            #expect(rig.writes == [Self.sv(15), Self.setURI(), Self.play, Self.stop])
            #expect(rig.ampSets == ["-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
            #expect(rig.settings.streamerPlayLatch == .volumeUp)
        }
    }

    // MARK: Review round 2

    @Test func r2ResumeJumpDuringMediaInfoLatches() async throws {
        try await withRig { rig in
            rig.prepare(volume: 15)
            rig.renderer.setOnAction { [amp = rig.amp] call in
                if call.action == "GetMediaInfo" {
                    amp.frontPanel(volume: 21)
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
            #expect(await rig.start(.resume) == .latched(.volumeUp))
            #expect(rig.writes.isEmpty)
            #expect(rig.ampSets == ["-v.15"])
            #expect(rig.amp.snapshot.volume == 15)
            #expect(SettingsStore(defaults: rig.defaults).streamerPlayLatch == .volumeUp)
        }
    }

    @Test func r2AboveCeilingAfterTheSwitchIsRefusedWithoutWrites() async throws {
        try await withRig { rig in
            rig.prepare(volume: 65, input: 3)
            rig.amp.setPacketObserver { [amp = rig.amp, playGuard = rig.playGuard] packet in
                guard packet == "-i.12" else { return }
                Task {
                    await playGuard.noteAppVolume(75)
                    amp.frontPanel(volume: 75)
                }
            }
            #expect(await rig.start() == .refused(.aboveCeiling))
            #expect(rig.writes.isEmpty)
            #expect(rig.ampSets == ["-i.12"])
            #expect(rig.amp.snapshot.volume == 75)
            #expect(rig.settings.streamerPlayLatch == nil)
        }
    }

    @Test func r2CallerCancelledAfterPlayStillStopsOwn() async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(2), postPlayingWatch: .seconds(1),
                                postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites.union(["Stop"]), timing: timing, { o in o.playingDelay = 0.3 }) { rig in
            rig.prepare(volume: 15)
            let run = Task { await rig.start() }
            #expect(await eventually { rig.writes.contains(Self.play) })
            run.cancel()
            try await Task.sleep(for: .milliseconds(100))
            rig.amp.frontPanel(volume: 22)
            #expect(await run.value == .latched(.volumeUp))
            #expect(rig.writes.contains(Self.stop))
            #expect(rig.renderer.transportState == "STOPPED")
            #expect(rig.amp.snapshot.volume == 15)
        }
    }

    @Test func r2LaunchArgumentBlobCannotRaiseTheCeilingOrClearTheLatch() {
        let defaults = makeDefaults()
        let stored = SettingsStore(defaults: defaults)
        stored.maxStreamerPlayVolume = 60
        stored.streamerPlayLatch = .volumeUp
        let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var probe = saved
        probe["streamerGuard"] = Data(#"{"maxPlayVolume":100}"#.utf8)
        defaults.setVolatileDomain(probe, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
        let relaunched = SettingsStore(defaults: defaults)
        #expect(relaunched.streamerPlayLatch != nil)
        #expect(relaunched.maxStreamerPlayVolume <= 60)
    }

    @Test func r2ForeignURIAfterOwnIsNeverStopped() async throws {
        let timing = PlayTiming(freshRead: .seconds(1), playingCap: .seconds(2), postPlayingWatch: .seconds(1),
                                postStopWatch: .milliseconds(300), pollInterval: .milliseconds(50))
        try await withRig(declaredWrites: Self.pushWrites, timing: timing, { o in o.playingDelay = 0.5 }) { rig in
            rig.prepare(volume: 15)
            let run = Task { await rig.start() }
            #expect(await eventually { rig.writes.contains(Self.play) })
            try await rig.foreignPost("AVTransport", "SetAVTransportURI",
                                      [("InstanceID", "0"), ("CurrentURI", Self.foreign), ("CurrentURIMetaData", "")])
            rig.amp.frontPanel(volume: 21)
            #expect(await run.value == .latched(.volumeUp))
            #expect(!rig.writes.contains(Self.stop))
            #expect(rig.renderer.currentURI == Self.foreign)
            #expect(rig.amp.snapshot.volume == 15)
        }
    }

    @Test func r2DownwardMoveAtInputSelectIsSyncedFromTheReread() async throws {
        try await withRig(declaredWrites: Self.pushWrites, { o in
            o.volumeMode = .followsAtInputSelect
            o.initialVolume = 10
        }) { rig in
            rig.prepare(volume: 15, input: 3)
            #expect(await rig.start() == .played)
            #expect(rig.writes == [Self.sv(10), Self.setURI(), Self.play])
            #expect(rig.amp.snapshot.volume == 10)
        }
    }

    @Test func r2GuardSettingsWithMissingFieldsTakeDefaults() {
        let defaults = makeDefaults()
        defaults.set(Data(#"{"lastOwnStreamURI":"http://127.0.0.1:9/x.flac"}"#.utf8), forKey: "streamerGuard")
        let settings = SettingsStore(defaults: defaults)
        #expect(settings.streamerPlayLatch == nil)
        #expect(settings.maxStreamerPlayVolume == 70)
        #expect(settings.lastOwnStreamURI == "http://127.0.0.1:9/x.flac")
    }

    @Test func r2UnreadableBlobLatchesAtTheModelMinimum() {
        let defaults = makeDefaults()
        defaults.set("NO", forKey: "streamerGuard")
        let settings = SettingsStore(defaults: defaults)
        #expect(settings.streamerPlayLatch == .settingsUnreadable)
        #expect(settings.maxStreamerPlayVolume == settings.capabilities.volumeRange.lowerBound)
    }

    @Test func r2WriteActionsAreExactlyTheFivePlanned() {
        #expect(WriteAction.allCases.map(\.rawValue) == ["SetAVTransportURI", "Play", "Pause", "Stop", "SetVolume"])
    }

    // MARK: Settings and ledger

    @Test func latchSurvivesANewStoreAndUnreadableReadsLatched() {
        let defaults = makeDefaults()
        SettingsStore(defaults: defaults).streamerPlayLatch = .unmuted
        #expect(SettingsStore(defaults: defaults).streamerPlayLatch == .unmuted)
        defaults.set(false, forKey: "streamerPlayLatch")
        #expect(SettingsStore(defaults: defaults).streamerPlayLatch == .unmuted)
        defaults.set("NO", forKey: "streamerGuard")
        #expect(SettingsStore(defaults: defaults).streamerPlayLatch == .settingsUnreadable)
    }

    @Test func ledgerRecordsOwnOnlyThroughTheGuard() async throws {
        try await withRig(declaredWrites: Self.pushWrites) { rig in
            rig.prepare(volume: 15)
            #expect(await rig.controller.ledger.ownSession(for: Self.own) == nil)
            #expect(await rig.start() == .played)
            #expect(await rig.controller.ledger.ownSession(for: Self.own)?.streamURI == Self.own)
            #expect(await rig.controller.ledger.ownSession(for: Self.other) == nil)
            #expect(rig.settings.lastOwnStreamURI == Self.own)
            let relaunched = PushLedger(lastOwnURI: SettingsStore(defaults: rig.defaults).lastOwnStreamURI)
            #expect(await relaunched.ownSession(for: Self.own) != nil)
            await relaunched.observe(currentURI: nil)
            #expect(await relaunched.ownSession(for: Self.own) == nil)
        }
    }

    @Test func volumeNotesFollowTheActions() {
        #expect(AmpController.volumeNote(for: [.volumeUp, .volumeUp], current: 30) == 32)
        #expect(AmpController.volumeNote(for: [.setVolume(20), .volumeUp], current: 30) == 21)
        #expect(AmpController.volumeNote(for: [.power(true)], current: 30) == nil)
        #expect(AmpController.volumeNote(for: [.volumeUp], current: nil) == nil)
    }
}

/// A thread-safe counter for `onAction` hooks; `bump` returns the new count.
final class HookCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
}
