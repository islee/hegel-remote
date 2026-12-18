import Foundation
import HegelFakeAmp
import HegelStreamer
import Testing
@testable import HegelRemoteCore

/// The read-only streamer driver against the FakeRenderer rig (writes only through the rig's helpers) and capture A.
@Suite struct StreamerDriverTests {
    static let uri = "http://192.0.2.30:32469/track.flac"
    static let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
        + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"1\" parentID=\"0\" restricted=\"1\">"
        + "<dc:title>Fixture Title</dc:title><upnp:artist>Fixture Artist</upnp:artist><upnp:album>Fixture Album</upnp:album>"
        + "<upnp:class>object.item.audioItem.musicTrack</upnp:class>"
        + "<res protocolInfo=\"http-get:*:audio/flac:*\" duration=\"0:03:00.000\" sampleFrequency=\"44100\" bitsPerSample=\"16\" "
        + "nrAudioChannels=\"2\">http://192.0.2.30:32469/track.flac</res></item></DIDL-Lite>"

    let rigs = FakeRendererTests()

    func driver(_ rig: FakeRendererTests.Rig, info: URL? = nil) -> StreamerDriver {
        StreamerDriver(descriptionURL: rig.renderer.descriptionURL, airPlayInfoURL: info, http: URLSessionHTTPClient())
    }

    func play(_ rig: FakeRendererTests.Rig) async throws {
        try await rig.setURI(Self.uri, metadata: Self.didl)
        _ = try await rig.play()
    }

    @Test func declaresNoCommandsAndSendsNothing() async throws {
        let rig = try await rigs.makeRig()
        defer { rig.stop() }
        let d = driver(rig, info: rig.renderer.airPlayInfoURL)
        #expect(d.commands == [] && d.reportsState && d.unavailableReason == nil)
        for command in PlaybackCommand.allCases {
            await #expect(throws: PlaybackError.unavailable(StreamerDriver.readOnlyReason)) { try await d.send(command) }
        }
        #expect(rigs.count(rig.events, .renderer, .received, prefix: "") == 0)
    }

    @Test func noMediaWithoutHintIsIdle() async throws {
        let rig = try await rigs.makeRig { $0.airPlayFlags = 0x4 }
        defer { rig.stop() }
        let state = try #require(try await driver(rig, info: rig.renderer.airPlayInfoURL).poll())
        #expect(state.origin == .idle && state.phase == .stopped && state.commands == [])
    }

    @Test func noMediaWithHintIsAirPlayHint() async throws {
        let rig = try await rigs.makeRig { $0.airPlayFlags = 0x804 }
        defer { rig.stop() }
        let state = try #require(try await driver(rig, info: rig.renderer.airPlayInfoURL).poll())
        #expect(state.origin == .airPlayHint && state.commands == [])
        #expect(NowPlayingLines(state) == NowPlayingLines(title: nil, subtitle: nil, detail: nil, chip: "AirPlay in use (hint)"))
    }

    @Test func playingWithDIDLFillsTheCardOverTheHint() async throws {
        let rig = try await rigs.makeRig { $0.airPlayFlags = 0x804 }
        defer { rig.stop() }
        try await play(rig)
        rig.renderer.advance(seconds: 42)
        let state = try #require(try await driver(rig, info: rig.renderer.airPlayInfoURL).poll())
        #expect(state.phase == .playing)
        #expect(state.title == "Fixture Title" && state.artist == "Fixture Artist" && state.album == "Fixture Album")
        #expect(state.formatLine == "FLAC · 16-bit / 44.1 kHz · 2 ch")
        #expect(state.positionSeconds == 42 && state.durationSeconds == 180)
        #expect(state.origin == .upnp(owner: .foreign(host: "192.0.2.30")))
        #expect(state.commands == [])
    }

    @Test func pausedAndStoppedItems() async throws {
        let rig = try await rigs.makeRig { $0.airPlayFlags = 0x4 }
        defer { rig.stop() }
        let d = driver(rig, info: rig.renderer.airPlayInfoURL)
        try await play(rig)
        _ = try await rig.post("AVTransport", "Pause", [("InstanceID", "0")])
        let paused = try #require(try await d.poll())
        #expect(paused.phase == .paused && paused.origin == .upnp(owner: .foreign(host: "192.0.2.30")))
        _ = try await rig.post("AVTransport", "Stop", [("InstanceID", "0")])
        let stopped = try #require(try await d.poll())
        #expect(stopped.phase == .stopped && stopped.title == "Fixture Title")
        #expect(stopped.origin == .upnp(owner: .foreign(host: "192.0.2.30")))
        rig.renderer.setAirPlayFlags(0x804)
        #expect(try await d.poll()?.origin == .airPlayHint)
    }

    @Test func rendererDownThrows() async throws {
        let rig = try await rigs.makeRig()
        let d = driver(rig)
        rig.stop()
        await #expect(throws: (any Error).self) { try await d.poll() }
    }

    @Test func infoDownFallsBackToUPnP() async throws {
        let rig = try await rigs.makeRig { $0.airPlayFlags = 0x804 }
        defer { rig.stop() }
        let bad = rig.renderer.airPlayInfoURL.deletingLastPathComponent().appendingPathComponent("nope")
        let d = driver(rig, info: bad)
        #expect(try await d.poll()?.origin == .idle)
        try await play(rig)
        guard case .upnp = try await d.poll()?.origin else {
            Issue.record("expected a UPnP origin")
            return
        }
    }

    @Test func captureAIsHintOrIdle() async throws {
        let withInfo = StreamerDriver(descriptionURL: LiveCapture.descriptionURL, airPlayInfoURL: LiveCapture.infoURL,
                                      http: CaptureHTTP.captureA())
        #expect(try await withInfo.poll()?.origin == .airPlayHint)
        let without = StreamerDriver(descriptionURL: LiveCapture.descriptionURL, airPlayInfoURL: nil, http: CaptureHTTP.captureA())
        #expect(try await without.poll()?.origin == .idle)
    }

    @Test func nowPlayingLinesFromState() {
        var state = PlaybackState(phase: .playing, title: "T", artist: "A", album: "Al", formatLine: "FLAC",
                                  positionSeconds: 42, durationSeconds: 180, origin: .upnp(owner: .foreign(host: nil)))
        #expect(NowPlayingLines(state) == NowPlayingLines(title: "T", subtitle: "A · Al", detail: "FLAC · 0:42 / 3:00", chip: nil))
        state.album = nil
        #expect(NowPlayingLines(state)?.subtitle == "A")
        #expect(NowPlayingLines(PlaybackState(phase: .stopped, origin: .idle)) == nil)
        #expect(NowPlayingLines(nil) == nil)
        #expect(NowPlayingLines(PlaybackState(phase: .playing)) == nil)
    }

    @Test func clockFormatting() {
        #expect(PlaybackState.clock(0) == "0:00")
        #expect(PlaybackState.clock(59.9) == "0:59")
        #expect(PlaybackState.clock(61) == "1:01")
        #expect(PlaybackState.clock(3661) == "1:01:01")
        #expect(PlaybackState(phase: .playing, positionSeconds: 42).positionLine == "0:42")
        #expect(PlaybackState(phase: .playing, durationSeconds: 180).positionLine == nil)
    }

    @Test func clockSurvivesNonFiniteAndHugeValues() {
        #expect(PlaybackState.clock(.infinity) == "0:00")
        #expect(PlaybackState.clock(.nan) == "0:00")
        #expect(PlaybackState.clock(-.infinity) == "0:00")
        #expect(PlaybackState.clock(1e30) == "99:00:00")
        #expect(PlaybackState(phase: .playing, positionSeconds: 5, durationSeconds: 0).positionLine == "0:05")
    }

    @Test func zeroTrackDurationFallsBackToTheResourceDuration() async throws {
        let position = LiveCapture.bGetPositionInfo.replacingOccurrences(of: "<TrackDuration>0:03:38.000", with: "<TrackDuration>0:00:00")
        func poll(position: String, media: String) async throws -> PlaybackState {
            let http = CaptureHTTP(description: LiveCapture.bDescription, bodies: [
                "GetTransportInfo": LiveCapture.bGetTransportInfo, "GetMediaInfo": media, "GetPositionInfo": position,
            ])
            let driver = StreamerDriver(descriptionURL: LiveCapture.descriptionURL, airPlayInfoURL: nil, http: http)
            return try #require(try await driver.poll())
        }
        let withRes = try await poll(position: position, media: LiveCapture.bGetMediaInfo)
        #expect(withRes.durationSeconds == 218)
        #expect(NowPlayingLines(withRes)?.detail?.hasSuffix("0:34 / 3:38") == true)
        let noRes = "duration=&quot;0:03:38.000&quot; "
        let bare = try await poll(position: position.replacingOccurrences(of: noRes, with: ""),
                                  media: LiveCapture.bGetMediaInfo.replacingOccurrences(of: noRes, with: ""))
        #expect(bare.durationSeconds == nil)
        #expect(NowPlayingLines(bare)?.detail?.hasSuffix("/ 0:00") == false)
        #expect(NowPlayingLines(bare)?.detail?.hasSuffix("0:34") == true)
    }

    @Test func deviceTextIsCleanedAndCapped() {
        let state = PlaybackState(phase: .playing, title: "\u{202E}evil\u{200B}\ntitle\u{0007}\u{FEFF}", artist: String(repeating: "a", count: 300),
                                  album: "Al\r\nbum", origin: .upnp(owner: .foreign(host: nil)))
        let lines = NowPlayingLines(state)
        #expect(lines?.title == "evil title")
        #expect(lines?.subtitle?.count == 200)
        #expect(NowPlayingLines(PlaybackState(phase: .playing, title: String(repeating: "t", count: 500),
                                              origin: .upnp(owner: .foreign(host: nil))))?.title?.count == 200)
        #expect(NowPlayingLines(PlaybackState(phase: .playing, title: "\u{202E}\u{200B}", origin: .upnp(owner: .foreign(host: nil)))) == nil)
    }
}
