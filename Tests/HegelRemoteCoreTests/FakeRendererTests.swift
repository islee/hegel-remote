import Foundation
import HegelClient
import HegelFakeAmp
import HegelProtocol
import HegelStreamer
import Testing

/// FakeRenderer and FakeAmp as one rig. Reads go through HegelStreamer's `RendererReader` (the independent parser);
/// writes are envelopes written in this file with its own escape, so the fake is never checked against its own codec.
@Suite struct FakeRendererTests {
    struct Rig {
        let amp: FakeAmp
        let renderer: FakeRenderer
        let reader: RendererReader

        var events: EventLog { amp.events }

        func stop() {
            renderer.stop()
            amp.stop()
        }

        func post(_ kind: String, _ action: String, _ args: [(String, String)] = []) async throws -> (status: Int, body: String) {
            let service = try #require(try await reader.description().service(kind))
            func esc(_ s: String) -> String {
                s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
            }
            let inner = args.map { "<\($0.0)>\(esc($0.1))</\($0.0)>" }.joined()
            let xml = "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>"
                + "<u:\(action) xmlns:u=\"\(service.serviceType)\">\(inner)</u:\(action)></s:Body></s:Envelope>"
            var request = URLRequest(url: service.controlURL)
            request.httpMethod = "POST"
            request.setValue("\"\(service.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
            request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(xml.utf8)
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
        }

        func raw(_ kind: String, soapAction: String?, body: String) async throws -> (status: Int, body: String) {
            let service = try #require(try await reader.description().service(kind))
            var request = URLRequest(url: service.controlURL)
            request.httpMethod = "POST"
            if let soapAction { request.setValue(soapAction, forHTTPHeaderField: "SOAPACTION") }
            request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
        }

        func setVolume(_ n: Int) async throws {
            _ = try await post("RenderingControl", "SetVolume", [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(n))])
        }

        func setURI(_ uri: String = "http://127.0.0.1:9/track.flac", metadata: String = "") async throws {
            _ = try await post("AVTransport", "SetAVTransportURI",
                               [("InstanceID", "0"), ("CurrentURI", uri), ("CurrentURIMetaData", metadata)])
        }

        func play() async throws -> (status: Int, body: String) {
            try await post("AVTransport", "Play", [("InstanceID", "0"), ("Speed", "1")])
        }
    }

    func makeRig(declaredWrites: Set<String>? = nil, _ configure: (inout FakeRenderer.Options) -> Void = { _ in }) async throws -> Rig {
        let amp = try await FakeAmp.start()
        var options = FakeRenderer.Options()
        options.declaredWrites = declaredWrites
        configure(&options)
        let renderer = try await FakeRenderer.start(amp: amp, options: options)
        return Rig(amp: amp, renderer: renderer, reader: RendererReader(descriptionURL: renderer.descriptionURL))
    }

    func eventually(_ timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func count(_ log: EventLog, _ source: EventLog.Source, _ kind: EventLog.Kind, prefix: String) -> Int {
        log.entries.filter { $0.source == source && $0.kind == kind && $0.text.hasPrefix(prefix) }.count
    }

    func ampClient(_ amp: FakeAmp) async throws -> AmpClient {
        var config = AmpClientConfiguration()
        config.keepaliveInterval = nil
        let client = AmpClient(host: "127.0.0.1", port: amp.port, configuration: config)
        try await client.connect()
        return client
    }

    @Test func describes() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let description = try await rig.reader.description()
        #expect(description.friendlyName == "FAKEAMP H590")
        let avt = try #require(description.service("AVTransport"))
        #expect(avt.controlURL.host == "127.0.0.1")
        #expect(avt.controlURL.port == Int(rig.renderer.port))
        #expect(!avt.controlURL.path.contains("AVTransport"))
    }

    @Test func idleState() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        #expect(try await rig.reader.transportInfo().state == .noMedia)
        #expect(try await rig.reader.mediaInfo().currentURI == nil)
        #expect(try await rig.reader.volume() == 20)
        #expect(try await rig.reader.mute() == false)
        let sink = try await rig.reader.protocolInfoSink()
        #expect(sink.count == 14)
        #expect(sink.contains("http-get:*:audio/flac:*"))
        #expect(try await rig.reader.currentTransportActions().isEmpty)
    }

    @Test func didlRoundTrip() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"1\" parentID=\"0\" restricted=\"1\">"
            + "<dc:title>Rock &amp; Roll</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class>"
            + "<res protocolInfo=\"http-get:*:audio/flac:*\">http://127.0.0.1:9/a.flac</res></item></DIDL-Lite>"
        try await rig.setURI("http://127.0.0.1:9/a.flac", metadata: didl)
        let info = try await rig.reader.mediaInfo()
        #expect(info.metadata?.title == "Rock & Roll")
        #expect(info.metadata?.resources.first?.mime == "audio/flac")
        #expect(info.currentURI == "http://127.0.0.1:9/a.flac")
        let received = rig.events.entries.first { $0.source == .renderer && $0.kind == .received && $0.text.hasPrefix("SetAVTransportURI") }
        #expect(received?.text.contains("CurrentURIMetaData=<DIDL-Lite") == true)
    }

    @Test func inertNeverMovesAmp() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        #expect(rig.amp.snapshot.volume == 33)
        #expect(try await rig.reader.volume() == 40)
    }

    @Test func followsAtPlay() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlay }
        defer { rig.stop() }
        try await rig.setVolume(40)
        #expect(rig.amp.snapshot.volume == 33)
        try await rig.setURI()
        _ = try await rig.play()
        #expect(rig.amp.snapshot.volume == 40)
        let log = rig.events
        let received = try #require(log.index(.renderer, .received, "Play InstanceID=0 Speed=1"))
        let changed = try #require(log.index(.amp, .changed, "streamer -v.40"))
        let sent = try #require(log.index(.amp, .sent, "-v.40"))
        let reply = try #require(log.index(.renderer, .sent, "PlayResponse"))
        #expect(received < changed && changed < sent && sent < reply)
    }

    @Test func followsAtSetWithOffset() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtSet; $0.volumeOffset = 5 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        #expect(rig.amp.snapshot.volume == 45)
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.45"))
        let reply = try #require(rig.events.index(.renderer, .sent, "SetVolumeResponse"))
        #expect(changed < reply)
        try await rig.setURI()
        _ = try await rig.play()
        #expect(count(rig.events, .amp, .changed, prefix: "streamer") == 1)
    }

    @Test func followsAtInputSelect() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtInputSelect }
        defer { rig.stop() }
        rig.amp.frontPanel(input: 3)
        let client = try await ampClient(rig.amp)
        defer { Task { await client.disconnect() } }
        try await client.sendRaw(Array("-i.12\r".utf8))
        #expect(await eventually { rig.amp.snapshot.volume == 20 })
        let received = try #require(rig.events.index(.amp, .received, "-i.12"))
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.20"))
        #expect(received < changed)
        try await client.sendRaw(Array("-i.3\r".utf8))
        try await Task.sleep(for: .milliseconds(300))
        #expect(count(rig.events, .amp, .changed, prefix: "streamer") == 1)
    }

    @Test func followsAtPlayingMovesWhenPlaying() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        #expect(rig.amp.snapshot.volume == 33)
        _ = try await rig.play()
        #expect(rig.amp.snapshot.volume == 40)
        let playing = try #require(rig.events.index(.renderer, .changed, "state PLAYING"))
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.40"))
        let reply = try #require(rig.events.index(.renderer, .sent, "PlayResponse"))
        #expect(playing < changed && changed < reply)
    }

    @Test func followsAtPlayingWaitsOutTransition() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying; $0.playingDelay = 1 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        #expect(try await rig.reader.transportInfo().state == .transitioning)
        #expect(rig.amp.snapshot.volume == 33)
        #expect(await eventually(.seconds(3)) { rig.amp.snapshot.volume == 40 })
        let reply = try #require(rig.events.index(.renderer, .sent, "PlayResponse"))
        let playing = try #require(rig.events.index(.renderer, .changed, "state PLAYING"))
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.40"))
        #expect(reply < playing && playing < changed)
        #expect(count(rig.events, .amp, .changed, prefix: "streamer") == 1)
    }

    @Test func followsAtPlayingStopDuringTransitionNeverMoves() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying; $0.playingDelay = 1 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        _ = try await rig.post("AVTransport", "Stop", [("InstanceID", "0")])
        try await Task.sleep(for: .milliseconds(1500))
        #expect(rig.renderer.transportState == "STOPPED")
        #expect(rig.amp.snapshot.volume == 33)
    }

    @Test func followsAtPlayingSecondPlayRestartsTransition() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying; $0.playingDelay = 2 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        try await Task.sleep(for: .milliseconds(1000))
        _ = try await rig.play()
        try await Task.sleep(for: .milliseconds(1500))
        #expect(rig.amp.snapshot.volume == 33)
        #expect(await eventually(.seconds(3)) { rig.amp.snapshot.volume == 40 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(count(rig.events, .amp, .changed, prefix: "streamer") == 1)
    }

    @Test func followsAtPlayingMovesAgainOnResume() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        #expect(rig.amp.snapshot.volume == 40)
        _ = try await rig.post("AVTransport", "Pause", [("InstanceID", "0")])
        rig.amp.frontPanel(volume: 25)
        _ = try await rig.play()
        #expect(rig.amp.snapshot.volume == 40)
        #expect(count(rig.events, .amp, .changed, prefix: "streamer") == 2)
    }

    @Test func moveLagMovesAfterTheReply() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtSet; $0.moveLag = 1 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        #expect(rig.amp.snapshot.volume == 33)
        #expect(await eventually(.seconds(3)) { rig.amp.snapshot.volume == 40 })
        let reply = try #require(rig.events.index(.renderer, .sent, "SetVolumeResponse"))
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.40"))
        #expect(reply < changed)
    }

    @Test func moveLagAfterPlaying() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying; $0.playingDelay = 1; $0.moveLag = 1 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        #expect(await eventually(.seconds(3)) { rig.renderer.transportState == "PLAYING" })
        #expect(rig.amp.snapshot.volume == 33)
        #expect(await eventually(.seconds(3)) { rig.amp.snapshot.volume == 40 })
        let playing = try #require(rig.events.index(.renderer, .changed, "state PLAYING"))
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.40"))
        #expect(playing < changed)
    }

    @Test func moveLagSurvivesRendererStopButNotTeardown() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlay; $0.moveLag = 1 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        _ = try await rig.post("AVTransport", "Stop", [("InstanceID", "0")])
        #expect(await eventually(.seconds(3)) { rig.amp.snapshot.volume == 40 })
        rig.amp.frontPanel(volume: 33)
        _ = try await rig.play()
        rig.renderer.stop()
        try await Task.sleep(for: .milliseconds(1500))
        #expect(rig.amp.snapshot.volume == 33)
    }

    @Test func moveLagStartsOnSetURIFollowsAtPlayMovesTwiceAfterStop() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlay; $0.startsOnSetURI = true; $0.moveLag = 1 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        _ = try await rig.play()
        _ = try await rig.post("AVTransport", "Stop", [("InstanceID", "0")])
        #expect(count(rig.events, .amp, .changed, prefix: "streamer") == 0)
        #expect(await eventually(.seconds(3)) { count(rig.events, .amp, .changed, prefix: "streamer") == 2 })
        let stopReply = try #require(rig.events.index(.renderer, .sent, "StopResponse"))
        let firstMove = try #require(rig.events.index(.amp, .changed, prefix: "streamer"))
        #expect(stopReply < firstMove)
    }

    @Test func moveLagOnInputSelect() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtInputSelect; $0.moveLag = 1 }
        defer { rig.stop() }
        rig.amp.frontPanel(input: 12)
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.amp.snapshot.volume == 33)
        #expect(await eventually(.seconds(3)) { rig.amp.snapshot.volume == 20 })
    }

    @Test func startsOnSetURIHonoursPlayingDelay() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying; $0.startsOnSetURI = true; $0.playingDelay = 1 }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        #expect(try await rig.reader.transportInfo().state == .transitioning)
        #expect(rig.amp.snapshot.volume == 33)
        #expect(await eventually(.seconds(3)) { rig.amp.snapshot.volume == 40 })
        let reply = try #require(rig.events.index(.renderer, .sent, "SetAVTransportURIResponse"))
        let playing = try #require(rig.events.index(.renderer, .changed, "state PLAYING"))
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.40"))
        #expect(reply < playing && playing < changed)
        #expect(rig.events.index(.renderer, .received, prefix: "Play") == nil)
    }

    @Test func followsAtPlayingOnSetURIStart() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlaying; $0.startsOnSetURI = true }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        #expect(rig.amp.snapshot.volume == 40)
    }

    @Test func followsAtInputSelectFromFrontPanel() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtInputSelect }
        defer { rig.stop() }
        rig.amp.frontPanel(input: 3)
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.amp.snapshot.volume == 33)
        rig.amp.frontPanel(input: 12)
        #expect(await eventually { rig.amp.snapshot.volume == 20 })
        let selected = try #require(rig.events.index(.amp, .changed, "frontPanel -i.12"))
        let changed = try #require(rig.events.index(.amp, .changed, "streamer -v.20"))
        #expect(selected < changed)
        #expect(count(rig.events, .amp, .changed, prefix: "streamer") == 1)
    }

    @Test func startsOnSetURI() async throws {
        let rig = try await makeRig { $0.volumeMode = .followsAtPlay; $0.startsOnSetURI = true }
        defer { rig.stop() }
        try await rig.setVolume(40)
        try await rig.setURI()
        #expect(try await rig.reader.transportInfo().state == .playing)
        #expect(rig.amp.snapshot.volume == 40)
        #expect(rig.events.index(.renderer, .received, prefix: "Play") == nil)
    }

    @Test func playingDelay() async throws {
        let rig = try await makeRig { $0.playingDelay = 1 }
        defer { rig.stop() }
        try await rig.setURI()
        _ = try await rig.play()
        #expect(try await rig.reader.transportInfo().state == .transitioning)
        #expect(await eventually(.seconds(3)) { rig.renderer.transportState == "PLAYING" })
    }

    @Test func finishTrack() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        try await rig.setURI()
        _ = try await rig.play()
        #expect(try await rig.reader.transportInfo().state == .playing)
        rig.renderer.finishTrack()
        #expect(try await rig.reader.transportInfo().state == .stopped)
        #expect(try await rig.reader.positionInfo().relTimeSeconds == 0)

        let clearing = try await makeRig { $0.clearsURIAtEnd = true }
        defer { clearing.stop() }
        try await clearing.setURI()
        _ = try await clearing.play()
        clearing.renderer.finishTrack()
        #expect(try await clearing.reader.transportInfo().state == .noMedia)
        #expect(try await clearing.reader.mediaInfo().currentURI == nil)
    }

    @Test func advancePosition() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        try await rig.setURI()
        _ = try await rig.play()
        rig.renderer.advance(seconds: 30)
        let position = try await rig.reader.positionInfo()
        #expect(position.relTimeSeconds == 30)
        #expect(position.durationSeconds == 180)
    }

    @Test func transportTransitions() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let early = try await rig.play()
        #expect(early.status == 500)
        #expect(early.body.contains("<errorCode>701</errorCode>"))
        try await rig.setURI()
        _ = try await rig.play()
        _ = try await rig.post("AVTransport", "Pause", [("InstanceID", "0")])
        #expect(try await rig.reader.transportInfo().state == .paused)
        #expect(try await rig.reader.currentTransportActions() == ["Play", "Stop"])
        _ = try await rig.post("AVTransport", "Stop", [("InstanceID", "0")])
        #expect(try await rig.reader.transportInfo().state == .stopped)
    }

    @Test func forbiddenActions() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        for (kind, action) in [("RenderingControl", "SetMute"), ("AVTransport", "Next"), ("AVTransport", "Previous"),
                               ("AVTransport", "SetPlayMode"), ("AVTransport", "Seek"), ("ConnectionManager", "SelectPreset")] {
            let result = try await rig.post(kind, action, [("InstanceID", "0")])
            #expect(result.status == 500, "\(action)")
            #expect(result.body.contains("<errorCode>401</errorCode>"), "\(action)")
            #expect(rig.events.index(.renderer, .sent, "\(action) fault 401") != nil, "\(action)")
        }
        #expect(rig.renderer.transportState == "NO_MEDIA_PRESENT")
        #expect(rig.renderer.upnpVolume == 20)
    }

    private func envelope(_ action: String, type: String = "urn:schemas-upnp-org:service:RenderingControl:1") -> String {
        "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>"
            + "<u:\(action) xmlns:u=\"\(type)\"><InstanceID>0</InstanceID><Channel>Master</Channel></u:\(action)></s:Body></s:Envelope>"
    }

    private func expectFault(_ rig: Rig, _ result: (status: Int, body: String), code: Int, line: String) {
        #expect(result.status == 500, "\(line)")
        #expect(result.body.contains("<errorCode>\(code)</errorCode>"), "\(line)")
        #expect(rig.events.index(.renderer, .sent, line) != nil, "\(line)")
    }

    @Test func setVolumeRejectsBadValues() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        for bad in ["abc", "1.5", "", "101", "-1"] {
            let result = try await rig.post("RenderingControl", "SetVolume",
                                            [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", bad)])
            expectFault(rig, result, code: 402, line: "SetVolume fault 402")
        }
        #expect(rig.renderer.upnpVolume == 20)
        #expect(rig.events.index(.renderer, .changed, prefix: "volume") == nil)
    }

    @Test func missingSoapActionHeader() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let result = try await rig.raw("RenderingControl", soapAction: nil, body: envelope("GetVolume"))
        expectFault(rig, result, code: 401, line: "- fault 401")
        #expect(rig.events.index(.renderer, .received, prefix: "GetVolume") == nil)
    }

    @Test func soapActionServiceTypeMustMatchControlPath() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let result = try await rig.raw("RenderingControl",
                                       soapAction: "\"urn:schemas-upnp-org:service:AVTransport:1#GetVolume\"",
                                       body: envelope("GetVolume"))
        expectFault(rig, result, code: 401, line: "GetVolume fault 401")
        #expect(rig.events.index(.renderer, .received, prefix: "GetVolume") == nil)
    }

    @Test func malformedBodyAndWrongActionElement() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let header = "\"urn:schemas-upnp-org:service:RenderingControl:1#GetVolume\""
        let malformed = try await rig.raw("RenderingControl", soapAction: header, body: "<s:Envelope><s:Body><u:GetVolume>")
        expectFault(rig, malformed, code: 401, line: "GetVolume fault 401")
        let wrong = try await rig.raw("RenderingControl", soapAction: header, body: envelope("GetMute"))
        expectFault(rig, wrong, code: 401, line: "GetVolume fault 401")
        #expect(rig.events.entries.filter { $0.text == "GetVolume fault 401" }.count == 2)
        #expect(rig.events.index(.renderer, .received, prefix: "GetVolume") == nil)
    }

    @Test func missingRequiredArguments() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let cases: [(String, String, [(String, String)])] = [
            ("AVTransport", "Play", [("InstanceID", "0")]),
            ("AVTransport", "SetAVTransportURI", [("InstanceID", "0"), ("CurrentURI", "http://127.0.0.1:9/a.flac")]),
            ("AVTransport", "GetTransportInfo", []),
            ("RenderingControl", "GetVolume", [("InstanceID", "0")]),
            ("RenderingControl", "SetVolume", [("InstanceID", "0"), ("DesiredVolume", "30")]),
            ("RenderingControl", "GetMute", [("InstanceID", "0")]),
        ]
        for (kind, action, args) in cases {
            let result = try await rig.post(kind, action, args)
            expectFault(rig, result, code: 402, line: "\(action) fault 402")
        }
        #expect(rig.renderer.currentURI == "")
        #expect(rig.renderer.transportState == "NO_MEDIA_PRESENT")
        #expect(rig.renderer.upnpVolume == 20)
    }

    @Test func secondPlayDuringTransitionDoesNotFlipEarly() async throws {
        let rig = try await makeRig { $0.playingDelay = 1.5 }
        defer { rig.stop() }
        try await rig.setURI()
        _ = try await rig.play()
        try await Task.sleep(for: .milliseconds(900))
        _ = try await rig.play()
        try await Task.sleep(for: .milliseconds(900))
        #expect(rig.renderer.transportState == "TRANSITIONING")
        #expect(await eventually(.seconds(3)) { rig.renderer.transportState == "PLAYING" })
    }

    @Test func failingAction() async throws {
        let rig = try await makeRig { $0.failing = ["Play"] }
        defer { rig.stop() }
        try await rig.setURI()
        let result = try await rig.play()
        #expect(result.status == 500)
        #expect(result.body.contains("<errorCode>501</errorCode>"))
        #expect(rig.renderer.transportState == "STOPPED")
    }

    @Test func onActionRunsBeforeReply() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let amp = rig.amp
        let renderer = rig.renderer
        renderer.setOnAction { request in
            if request.action == "SetVolume" {
                amp.frontPanel(volume: 10)
                _ = renderer.upnpVolume
            }
        }
        try await rig.setVolume(40)
        let changed = try #require(rig.events.index(.amp, .changed, "frontPanel -v.10"))
        let reply = try #require(rig.events.index(.renderer, .sent, "SetVolumeResponse"))
        #expect(changed < reply)
    }

    @Test func crossDeviceOrder() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let client = try await ampClient(rig.amp)
        defer { Task { await client.disconnect() } }
        try await client.sendRaw(Array("-v.?\r".utf8))
        #expect(await eventually { rig.events.index(.amp, .received, "-v.?") != nil })
        _ = try await rig.reader.volume()
        try await client.sendRaw(Array("-m.?\r".utf8))
        #expect(await eventually { rig.events.index(.amp, .received, "-m.?") != nil })
        let a = try #require(rig.events.index(.amp, .received, "-v.?"))
        let b = try #require(rig.events.index(.renderer, .received, prefix: "GetVolume"))
        let c = try #require(rig.events.index(.amp, .received, "-m.?"))
        #expect(a < b && b < c)
    }

    @Test func airPlayInfo() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let before = try await AirPlayInfo.fetch(rig.renderer.airPlayInfoURL)
        #expect(before.statusFlags == 4)
        #expect(!before.sessionHint)
        rig.renderer.setAirPlayFlags(0x804)
        #expect(try await AirPlayInfo.fetch(rig.renderer.airPlayInfoURL).sessionHint)
    }

    @Test func ampLogsPackets() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let client = try await ampClient(rig.amp)
        defer { Task { await client.disconnect() } }
        try await client.sendRaw(Array("-v.?\r".utf8))
        #expect(await eventually { rig.events.index(.amp, .sent, "-v.33") != nil })
        let received = try #require(rig.events.index(.amp, .received, "-v.?"))
        let sent = try #require(rig.events.index(.amp, .sent, "-v.33"))
        #expect(received < sent)
        rig.amp.frontPanel(mute: true)
        let changed = try #require(rig.events.index(.amp, .changed, "frontPanel -m.1"))
        #expect(changed < (try #require(rig.events.index(.amp, .sent, "-m.1"))))
        #expect(rig.amp.snapshot.mute)
    }

    @Test func listenerRejectsOversizedRequest() async throws {
        let calls = CallCounter()
        let listener = try await FakeHTTPListener.start { _ in
            calls.bump()
            return FakeHTTPListener.Response(status: 200)
        }
        defer { listener.stop() }
        var request = URLRequest(url: URL(string: listener.baseURL + "/big")!)
        request.httpMethod = "POST"
        request.httpBody = Data(count: FakeHTTPListener.maxRequestBytes + 1)
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 413)
        #expect(calls.value == 0)
        #expect(listener.received.isEmpty)
    }

    @Test func redirectsAreNotFollowed() async throws {
        let moved = try await FakeHTTPListener.start { request in
            if request.path == "/moved" {
                return FakeHTTPListener.Response(status: 307, headers: ["Location": "/description.xml"])
            }
            return FakeHTTPListener.Response(status: 200, body: Data("<root/>".utf8))
        }
        defer { moved.stop() }
        let reader = RendererReader(descriptionURL: URL(string: moved.baseURL + "/moved")!)
        await #expect(throws: StreamerError.httpStatus(307)) { try await reader.description() }
        #expect(moved.received.map(\.path) == ["/moved"])

        let description = "<root xmlns=\"urn:schemas-upnp-org:device-1-0\"><device>"
            + "<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName>X</friendlyName><serviceList><service>"
            + "<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>"
            + "<controlURL>/ctl/avt</controlURL></service></serviceList></device></root>"
        let redirecting = try await FakeHTTPListener.start { request in
            request.path == "/description.xml"
                ? FakeHTTPListener.Response(status: 200, body: Data(description.utf8))
                : FakeHTTPListener.Response(status: 307, headers: ["Location": "/elsewhere"])
        }
        defer { redirecting.stop() }
        let reader2 = RendererReader(descriptionURL: URL(string: redirecting.baseURL + "/description.xml")!)
        await #expect(throws: StreamerError.httpStatus(307)) { try await reader2.transportInfo() }
        #expect(redirecting.received.map(\.path) == ["/description.xml", "/ctl/avt"])
    }

    @Test func unknownPath404() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        let (_, response) = try await URLSession(configuration: .ephemeral)
            .data(from: URL(string: "http://127.0.0.1:\(rig.renderer.port)/nope")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 404)
        #expect(rig.events.index(.renderer, .sent, "http 404 GET /nope") != nil)
    }

    @Test func strictRecordsUndeclaredWrite() async throws {
        let rig = try await makeRig(declaredWrites: [])
        defer { rig.stop() }
        try await rig.setURI()
        let (status, _) = try await rig.play()
        #expect(status == 200)
        #expect(rig.renderer.undeclared == ["SetAVTransportURI", "Play"])
        #expect(rig.renderer.transportState == "PLAYING")
    }

    @Test func strictIgnoresDeclaredWriteAndReads() async throws {
        let rig = try await makeRig(declaredWrites: ["SetAVTransportURI", "Play"])
        defer { rig.stop() }
        try await rig.setURI()
        _ = try await rig.play()
        _ = try await rig.reader.transportInfo()
        _ = try await rig.reader.volume()
        #expect(rig.renderer.undeclared.isEmpty)
    }

    @Test func strictRecordsFault401() async throws {
        let rig = try await makeRig(declaredWrites: ["Frobnicate"])
        defer { rig.stop() }
        let (status, _) = try await rig.post("AVTransport", "Frobnicate", [("InstanceID", "0")])
        #expect(status == 500)
        let (mismatch, _) = try await rig.raw("AVTransport", soapAction: "\"x#Play\"", body: "<nope/>")
        #expect(mismatch == 500)
        #expect(rig.renderer.undeclared == ["fault 401 Frobnicate", "fault 401 Play"])
    }

    @Test func nonStrictRecordsNothing() async throws {
        let rig = try await makeRig()
        defer { rig.stop() }
        try await rig.setURI()
        _ = try await rig.play()
        _ = try await rig.post("AVTransport", "Frobnicate", [("InstanceID", "0")])
        #expect(rig.renderer.undeclared.isEmpty)
    }
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
