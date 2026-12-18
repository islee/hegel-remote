import Foundation
import HegelClient
import HegelFakeAmp
import HegelProtocol
import HegelStreamer
import Testing
@testable import HegelRemoteCore

/// Refuses every request and records it, so a controller test never opens a socket it did not start.
actor OfflineHTTP: HTTPClient {
    private(set) var requests: [URLRequest] = []
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        throw URLError(.cannotConnectToHost)
    }
}

/// Throws for its first `failures` requests, then forwards to a real client.
actor FlakyHTTP: HTTPClient {
    private var remaining: Int
    private let real = URLSessionHTTPClient()
    init(failures: Int) { remaining = failures }
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if remaining > 0 {
            remaining -= 1
            throw URLError(.cannotConnectToHost)
        }
        return try await real.perform(request)
    }
}

/// Controller against the in-process FakeAmp: real sockets, real pacing, no UI.
@Suite @MainActor struct AmpControllerTests {
    /// Fast reconnect so the unreachable test does not wait on the default backoff.
    static let makeClient: @Sendable (AmpAddress) -> AmpClient = { address in
        var config = AmpClientConfiguration()
        config.connectTimeout = 1
        config.reconnectBase = 0.1
        config.reconnectCap = 0.2
        return AmpClient(host: address.host, port: address.port, configuration: config)
    }

    func makeController(amp: FakeAmp, settings: SettingsStore? = nil, http: any HTTPClient = OfflineHTTP()) -> AmpController {
        let s = settings ?? SettingsStore(defaults: makeDefaults())
        s.ampAddress = AmpAddress(host: "127.0.0.1", port: amp.port)
        return AmpController(settings: s, http: http, makeClient: Self.makeClient)
    }

    func waitUntil(_ timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    @Test func connectsAndMirrorsInitialState() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let settings = SettingsStore(defaults: makeDefaults())
        settings.update(InputSetting(number: 12, playback: .noTarget))
        let c = makeController(amp: amp, settings: settings)
        #expect(c.phase == .idle)
        c.connect()
        #expect(c.phase == .connecting)
        #expect(await waitUntil { c.isConnected && c.amp.isComplete })
        #expect(c.amp == AmpState(power: true, input: 12, volume: 33, mute: false))
        #expect(c.displayVolume == 33)
        #expect(c.currentInput?.name == "Network")
        #expect(c.playbackUnavailableReason == PlaybackDrivers.noTargetReason)
        #expect(c.playbackCommands.isEmpty)
        c.disconnect()
        #expect(c.phase == .idle)
    }

    @Test func noSavedAmpMeansConnectIsANoOp() {
        let c = AmpController(settings: SettingsStore(defaults: makeDefaults()), makeClient: Self.makeClient)
        c.connect()
        #expect(c.phase == .idle)
        c.setVolume(10)
        #expect(c.pendingVolume == nil)
        c.perform(.togglePower)
        #expect(c.lastError == "Not connected.")
    }

    @Test func frontPanelBroadcastsUpdateTheController() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let c = makeController(amp: amp)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })
        amp.frontPanel(volume: 50)
        amp.frontPanel(input: 1)
        amp.frontPanel(power: false)
        #expect(await waitUntil { c.amp.volume == 50 && c.amp.input == 1 && c.amp.power == false })
        c.disconnect()
    }

    @Test func wheelDetentsCoalesceIntoFewPacedWrites() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let c = makeController(amp: amp)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })
        amp.clearLog()

        for _ in 1...10 { c.nudgeVolume(by: 1) }
        #expect(c.pendingVolume == 43, "the readout follows the finger immediately")
        #expect(c.displayVolume == 43)
        #expect(await waitUntil { c.amp.volume == 43 && c.pendingVolume == nil })
        let writes = amp.receivedPackets.filter { $0.hasPrefix("-v.") }
        #expect(writes.last == "-v.43")
        #expect(writes.count <= 3, "10 detents must not become 10 packets: \(writes)")
        c.disconnect()
    }

    @Test func volumeIsClampedToTheModelRange() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let c = makeController(amp: amp)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })
        c.setVolume(250)
        #expect(c.pendingVolume == 100)
        #expect(await waitUntil { c.amp.volume == 100 })
        c.nudgeVolume(by: -500)
        #expect(await waitUntil { c.amp.volume == 0 && c.pendingVolume == nil })
        c.disconnect()
    }

    @Test func commandsReachTheAmp() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let settings = SettingsStore(defaults: makeDefaults())
        settings.update(InputSetting(number: 2, isEnabled: false))
        let c = makeController(amp: amp, settings: settings)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })

        c.togglePower()
        #expect(await waitUntil { c.amp.power == false })
        c.setPower(true)
        #expect(await waitUntil { c.amp.power == true })
        c.toggleMute()
        #expect(await waitUntil { c.amp.mute == true })
        c.selectInput(1)
        #expect(await waitUntil { c.amp.input == 1 })
        // Next skips the disabled input 2.
        c.selectNextInput()
        #expect(await waitUntil { c.amp.input == 3 })
        #expect(c.inputs.map(\.number).contains(2) == false)
        c.disconnect()
    }

    @Test func unreachableAmpIsReportedAndRecoversWhenItAppears() async throws {
        let probe = try await FakeAmp.start()
        let port = probe.port
        probe.stop()
        try await Task.sleep(for: .milliseconds(100))

        let settings = SettingsStore(defaults: makeDefaults())
        settings.ampAddress = AmpAddress(host: "127.0.0.1", port: port)
        let c = AmpController(settings: settings, makeClient: Self.makeClient)
        c.connect()
        #expect(await waitUntil(.seconds(4)) { if case .unreachable = c.phase { true } else { false } })

        let amp = try await FakeAmp.start(port: port)
        defer { amp.stop() }
        #expect(await waitUntil(.seconds(4)) { c.isConnected && c.amp.isComplete })
        c.disconnect()
    }

    @Test func reconnectAfterAddressChangeAndBackgroundCycle() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let c = makeController(amp: amp)
        c.connect()
        #expect(await waitUntil { c.isConnected })
        c.appDidEnterBackground()
        #expect(c.phase == .idle)
        #expect(await waitUntil { amp.clientCount == 0 })
        c.appDidBecomeActive()
        #expect(await waitUntil { c.isConnected && c.amp.isComplete })
        c.reconnect()
        #expect(await waitUntil { c.isConnected && c.amp.isComplete })
        c.disconnect()
    }

    @Test func playbackDriverFollowsTheCurrentInputAndPolls() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let server = try await FakeHTTPServer.start()
        defer { server.stop() }
        server.respond { _ in (200, PlexTimelineTests.liveSample.replacingOccurrences(of: "\"stopped\" time", with: "\"paused\" time")) }

        let settings = SettingsStore(defaults: makeDefaults())
        settings.update(InputSetting(number: 12, playback: .noTarget))
        settings.update(InputSetting(number: 1, name: "Pontus", playback: .target(.plexamp(host: "127.0.0.1", port: Int(server.port)))))
        let c = makeController(amp: amp, settings: settings, http: URLSessionHTTPClient())
        c.playbackPollInterval = .milliseconds(100)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })
        #expect(c.playbackUnavailableReason != nil, "Network has no target")
        #expect(c.playbackCommands.isEmpty)

        amp.frontPanel(input: 1)
        #expect(await waitUntil { c.playbackUnavailableReason == nil })
        #expect(await waitUntil { c.playbackState?.phase == .paused })
        #expect(c.playbackCommands == [.previous, .playPause, .next])

        c.playback(.playPause)
        #expect(await waitUntil { server.received.contains { $0.path.hasPrefix("/player/playback/playPause") } })

        // Mapping removed in settings: the row goes back to disabled after settingsDidChange().
        settings.update(InputSetting(number: 1, name: "Pontus"))
        c.settingsDidChange()
        #expect(c.playbackUnavailableReason == PlaybackDrivers.noTargetReason)
        #expect(await waitUntil { c.playbackState == nil })
        #expect(c.playbackCommands.isEmpty)
        c.disconnect()
    }

    @Test func automaticOnNetworkResolvesWithoutTheNetwork() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let offline = OfflineHTTP()
        let settings = SettingsStore(defaults: makeDefaults())
        let c = makeController(amp: amp, settings: settings, http: offline)
        c.playbackPollInterval = .milliseconds(100)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })
        #expect(c.playbackTarget == .ampStreamer(descriptionURL: "http://127.0.0.1:38400/description.xml", airPlayInfoURL: nil))
        #expect(c.playbackUnavailableReason == nil)
        #expect(c.playbackCommands.isEmpty)
        var seen: [URLRequest] = []
        for _ in 0..<150 where seen.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            seen = await offline.requests
        }
        #expect(!seen.isEmpty)
        #expect(seen.allSatisfy { $0.httpMethod == "GET" && $0.url?.absoluteString == "http://127.0.0.1:38400/description.xml" })

        settings.update(InputSetting(number: 12, playback: .noTarget))
        c.settingsDidChange()
        #expect(c.playbackTarget == nil)
        let plexamp = PlaybackTarget.plexamp(host: "192.0.2.187", port: 32500)
        settings.update(InputSetting(number: 12, playback: .target(plexamp)))
        c.settingsDidChange()
        #expect(c.playbackTarget == plexamp)
        c.disconnect()
    }

    func streamerController(_ rig: FakeRendererTests.Rig, http: any HTTPClient) -> AmpController {
        let settings = SettingsStore(defaults: makeDefaults())
        let target = PlaybackTarget.ampStreamer(descriptionURL: rig.renderer.descriptionURL.absoluteString, airPlayInfoURL: nil)
        settings.update(InputSetting(number: 12, playback: .target(target)))
        let c = makeController(amp: rig.amp, settings: settings, http: http)
        c.playbackPollInterval = .milliseconds(100)
        return c
    }

    func startPlaying(_ rig: FakeRendererTests.Rig) async throws {
        try await rig.setURI(StreamerDriverTests.uri, metadata: StreamerDriverTests.didl)
        _ = try await rig.play()
    }

    @Test func streamerStateReachesTheControllerAfterAFailedPoll() async throws {
        let rig = try await FakeRendererTests().makeRig()
        defer { rig.stop() }
        try await startPlaying(rig)
        let c = streamerController(rig, http: FlakyHTTP(failures: 2))
        c.connect()
        #expect(await waitUntil { c.nowPlaying?.title == "Fixture Title" })
        #expect(c.nowPlaying?.detail?.hasPrefix("FLAC") == true)
        #expect(c.playbackCommands.isEmpty)
        c.disconnect()
    }

    @Test func commandOutsideTheRowIsRefused() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let server = try await FakeHTTPServer.start()
        defer { server.stop() }
        server.respond { _ in (200, PlexTimelineTests.liveSample.replacingOccurrences(of: "\"stopped\" time", with: "\"paused\" time")) }
        let settings = SettingsStore(defaults: makeDefaults())
        settings.update(InputSetting(number: 1, playback: .target(.plexamp(host: "127.0.0.1", port: Int(server.port)))))
        let c = makeController(amp: amp, settings: settings, http: URLSessionHTTPClient())
        c.playbackPollInterval = .milliseconds(100)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })
        amp.frontPanel(input: 1)
        #expect(await waitUntil { c.playbackState?.phase == .paused })
        #expect(c.playbackCommands == [.previous, .playPause, .next])
        c.playback(.stop)
        #expect(c.lastError == PlaybackDrivers.commandNotInRowReason)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!server.received.contains { $0.path.hasPrefix("/player/playback/") })
        c.disconnect()
    }

    @Test func backgroundStopsPollingAndForegroundResumes() async throws {
        let rig = try await FakeRendererTests().makeRig()
        defer { rig.stop() }
        try await startPlaying(rig)
        let rigs = FakeRendererTests()
        let c = streamerController(rig, http: URLSessionHTTPClient())
        c.connect()
        #expect(await waitUntil { c.playbackState != nil })
        c.appDidEnterBackground()
        #expect(c.playbackState == nil && c.nowPlaying == nil)
        try await Task.sleep(for: .milliseconds(300))
        let n0 = rigs.count(rig.events, .renderer, .received, prefix: "GetTransportInfo")
        try await Task.sleep(for: .milliseconds(600))
        #expect(rigs.count(rig.events, .renderer, .received, prefix: "GetTransportInfo") == n0)
        c.appDidBecomeActive()
        #expect(await waitUntil { rigs.count(rig.events, .renderer, .received, prefix: "GetTransportInfo") > n0 && c.playbackState != nil })
        c.disconnect()
    }

    @Test func customButtonRunsThroughTheLiveConnection() async throws {
        let amp = try await FakeAmp.start()
        defer { amp.stop() }
        let c = makeController(amp: amp)
        c.connect()
        #expect(await waitUntil { c.amp.isComplete })
        c.run(.exampleLateNight)
        #expect(await waitUntil { c.amp.input == 12 && c.amp.volume == 25 })
        #expect(c.lastError == nil)
        c.disconnect()
    }

    @Test func errorMessagesAreHuman() {
        #expect(AmpController.message(for: AmpActionError.noReply(.volumeUp)) == "The amplifier did not answer (Volume +).")
        #expect(AmpController.message(for: PlaybackError.httpStatus(503)) == "The device answered HTTP 503.")
        #expect(AmpController.message(for: CustomButtonError.noConnection) == "Not connected to the amplifier.")
    }
}
