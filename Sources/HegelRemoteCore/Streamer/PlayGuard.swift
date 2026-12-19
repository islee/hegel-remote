// PlayGuard.swift: the one sequence every app-issued Play on the amp's renderer runs (push, resume, advance).
//
// Purpose: owner rule "sync before every app Play". A Play on the amp's renderer may set the amp to a stale UPnP volume
//   (observed 38 vs 25), so before each Play the guard reads the amp's volume fresh over IP control, sets the renderer's
//   UPnP volume to it, reads both back, and only then plays; it then watches the amp's volume and mute until the stream
//   has played for `postPlayingWatch`. An upward move nobody in this process asked for is restored over IP, the app's
//   own stream is stopped (a foreign one resumed by the app is paused) and pushes latch off until the user clears it.
//   `PlayPermit` is the token: `RendererTransport.setURI`, `play` and `setVolume` each consume one, and only this file
//   can make one, so no other code compiles those writes; the guard mints one per write, just before it.
// Context: the sequence (R2.3 F1-F14 and conditions C1-C10 of the stage-1 plan), in order:
//   precheck (latch, policy, streamer input) before any write; one short IP session of its own (`AmpSession`, never the
//   controller's socket); power read, and from standby `-p.1`, read back, refuse `.ampStarting` (C10, two taps);
//   the renderer's description fetched afresh and its `modelName` matched to the model row, else refused
//   `.rendererUnconfirmed` (#67);
//   baseline `-v.?`/`-m.?` BEFORE the input switch, which opens the watch window (C1); input read, `-i.<n>` only when it
//   differs (C8), then a second read; ceiling (C2); renderer volume set to v and read back; at a push or advance the
//   ledger records "own" and the URI is loaded (C3); IP re-read (a lower value: once more with the minimum, else refuse);
//   Play; poll the transport until PLAYING or `playingCap`; watch `postPlayingWatch` more. Every refusal or latch after
//   the URI is loaded stops the own stream (C3), and after every own stop the window stays open `postStopWatch`, where
//   one more restore is allowed (case 24): at most one restore in the window and one after the stop, never a loop.
//   Every exit after the window opens goes through `finish` (restores settled, own stream stopped, latch), and the
//   sequence runs in a task the caller's cancellation cannot reach. Downward moves are accepted (F7). `noteAppVolume` (awaited by `AmpController` before its own IP volume writes, C5)
//   raises what the current window accepts; a note outside a window is dropped. Starts are serialised by an in-flight
//   gate held until the post-stop watch ends (F14): actor methods alone interleave at every await. Notes do not queue.
//   The window watches every IP event in stream order; a fresh read is a reply received after its own query was sent.
// Dependencies: HegelClient (AmpClient), HegelProtocol (Command, AmpEvent), AmpActions (AmpSession), AmpAddress,
//   RendererTransport, PushLedger, ModelCapabilities (UPnPVolumeBehaviour).
import Foundation
import HegelClient
import HegelProtocol
import HegelStreamer

/// The guard's token for exactly one renderer write; consumed by the write. Never stored, never returned.
struct PlayPermit: ~Copyable, Sendable {
    private let sequence: UInt64

    fileprivate init(sequence: UInt64) { self.sequence = sequence }
}

/// Why the guard did not play, or why it latched.
public enum PlayRefusal: String, Sendable, Codable, Equatable, CaseIterable {
    case latched, unmeasured, unsafe, noStreamer, modelAssumed, rendererUnconfirmed, notOnStreamer, ampUnreachable, ampStarting, aboveCeiling
    case syncFailed, volumeMoved, rendererFailed, nothingToResume, neverPlaying, volumeUp, unmuted, settingsUnreadable

    public var message: String {
        switch self {
        case .latched: "Streamer playback is switched off after a volume jump; re-enable it in Settings."
        case .unmeasured: "Playing on the amp's streamer is experimental for this model; switch it on for this session first."
        case .unsafe: "Playing on this amp's streamer is not safe: it jumps to its own volume."
        case .noStreamer: "This amp model has no known streamer."
        case .modelAssumed: "The amp model is not confirmed; choose it in Settings to play on its streamer."
        case .rendererUnconfirmed: "The streamer at the amp's address did not report this amp's model; nothing was played."
        case .notOnStreamer: "The amp is not on its streamer input."
        case .ampUnreachable: "The amplifier did not answer in time; nothing was played."
        case .ampStarting: "The amp is starting; press Play again."
        case .aboveCeiling: "The amp's volume is above the streamer volume limit."
        case .syncFailed: "The streamer did not take the amp's volume; nothing was played."
        case .volumeMoved: "The volume changed while starting; nothing was played."
        case .rendererFailed: "The streamer did not accept the request."
        case .nothingToResume: "Nothing to resume on the streamer."
        case .neverPlaying: "The streamer did not start playing."
        case .volumeUp: "The amp's volume jumped up when the streamer started; it was put back and streamer playback is off."
        case .unmuted: "The amp unmuted when the streamer started; it was muted again and streamer playback is off."
        case .settingsUnreadable: "The streamer safety settings could not be read; streamer playback is off."
        }
    }
}

public enum PlayOutcome: Equatable, Sendable {
    case played
    case refused(PlayRefusal)
    case latched(PlayRefusal)
}

public enum PlayRequest: Equatable, Sendable {
    case push(uri: String, metadata: String)
    case resume
    case advance(uri: String, metadata: String)
}

/// What the guard may do for one start, snapshotted by the caller (`SettingsStore.streamerPlayPolicy`).
public struct PlayPolicy: Equatable, Sendable {
    public var behaviour: UPnPVolumeBehaviour
    public var streamerInput: Int?
    public var rendererModelNames: Set<String>
    public var ceiling: Int
    public var allowUnmeasured: Bool
    public var latched: Bool

    public init(behaviour: UPnPVolumeBehaviour, streamerInput: Int?, rendererModelNames: Set<String>, ceiling: Int,
                allowUnmeasured: Bool, latched: Bool) {
        self.behaviour = behaviour
        self.streamerInput = streamerInput
        self.rendererModelNames = rendererModelNames
        self.ceiling = ceiling
        self.allowUnmeasured = allowUnmeasured
        self.latched = latched
    }

    /// True when the renderer's reported model name, trimmed, is one of `rendererModelNames` (#67).
    public func acceptsRenderer(modelName: String?) -> Bool {
        Self.accepts(modelName, names: rendererModelNames)
    }

    static func accepts(_ modelName: String?, names: Set<String>) -> Bool {
        guard let trimmed = modelName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return false }
        return names.contains(trimmed)
    }
}

/// The guard's clocks. `postPlayingWatch` (5 s) is a design value, unvalidated: the sitting did not measure a Play-time
/// move lag, and a move later than the watch is not detectable by design.
public struct PlayTiming: Equatable, Sendable {
    public var freshRead: Duration
    public var playingCap: Duration
    public var postPlayingWatch: Duration
    public var postStopWatch: Duration
    public var pollInterval: Duration

    public init(freshRead: Duration, playingCap: Duration, postPlayingWatch: Duration, postStopWatch: Duration,
                pollInterval: Duration) {
        self.freshRead = freshRead
        self.playingCap = playingCap
        self.postPlayingWatch = postPlayingWatch
        self.postStopWatch = postStopWatch
        self.pollInterval = pollInterval
    }

    public static let standard = PlayTiming(freshRead: .seconds(2), playingCap: .seconds(15), postPlayingWatch: .seconds(5),
                                            postStopWatch: .seconds(5), pollInterval: .milliseconds(500))
}

/// Where one start runs: the renderer, the amp's IP address and the policy snapshot.
struct PlayTarget: Sendable {
    let transport: RendererTransport
    let amp: AmpAddress
    let policy: PlayPolicy
}

actor PlayGuard {
    private let ledger: PushLedger
    private let timing: PlayTiming
    private let persistLatch: @Sendable (PlayRefusal) async -> Void
    private var minted: UInt64 = 0
    private var latchedHere = false
    private var inFlight = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var generation = 0
    private var events: [AmpEvent] = []
    private var window: Window?
    private var restoresInFlight = 0

    /// The watch window of one start: what the amp's volume may be without counting as an excursion.
    private final class Window {
        var accepted: Int
        var noted: Int?
        let mutedAtStart: Bool
        var excursion: PlayRefusal?
        var volumeRestores = 1
        var muteRestores = 1

        init(accepted: Int, muted: Bool) {
            self.accepted = accepted
            mutedAtStart = muted
        }
    }

    private struct Abort: Error { let reason: PlayRefusal }

    init(ledger: PushLedger, timing: PlayTiming = .standard, latch: @escaping @Sendable (PlayRefusal) async -> Void = { _ in }) {
        self.ledger = ledger
        self.timing = timing
        persistLatch = latch
    }

    /// Raises what the open window accepts to `volume`; dropped when no window is open.
    func noteAppVolume(_ volume: Int) {
        guard let window else { return }
        window.noted = max(window.noted ?? volume, volume)
    }

    /// Forgets the in-process latch (the persisted one is the caller's to clear).
    func clearLatch() { latchedHere = false }

    /// Runs one start to its end even when the caller's task is cancelled: once the gate is taken, the sequence runs
    /// in a task of its own, so a cancelled caller can neither cut a Stop, a restore or the latch short nor make the
    /// sleeping loops spin.
    func start(_ request: PlayRequest, target: PlayTarget) async -> PlayOutcome {
        await acquire()
        defer { release() }
        // CRITICAL: an unstructured task does not inherit the caller's cancellation (C3: own stream stopped regardless).
        return await Task { await self.startUncancelled(request, target: target) }.value
    }

    private func startUncancelled(_ request: PlayRequest, target: PlayTarget) async -> PlayOutcome {
        let policy = target.policy
        if policy.latched || latchedHere { return .refused(.latched) }
        if policy.behaviour == .unsafe { return .refused(.unsafe) }
        if policy.behaviour == .unmeasured && !policy.allowUnmeasured { return .refused(.unmeasured) }
        guard let input = policy.streamerInput else { return .refused(.noStreamer) }
        do {
            return try await AmpSession.run(target.amp, connectTimeout: seconds(timing.freshRead)) { client in
                await self.run(request, input: input, ceiling: policy.ceiling,
                                 rendererModelNames: policy.rendererModelNames, transport: target.transport, client: client)
            }
        } catch {
            return .refused(.ampUnreachable)
        }
    }

    // MARK: The sequence

    private func run(_ request: PlayRequest, input: Int, ceiling: Int, rendererModelNames: Set<String>, transport: RendererTransport,
                     client: AmpClient) async -> PlayOutcome {
        generation += 1
        let run = generation
        events = []
        window = nil
        let stream = client.events
        let pump = Task { for await event in stream { await self.ingest(event, run: run, client: client) } }
        defer {
            pump.cancel()
            window = nil
        }
        var own: OwnSession?
        var played = false
        do {
            guard await client.waitForInitialState(timeout: seconds(timing.freshRead)) else { return .refused(.ampUnreachable) }
            let on = try await exchange(.power(.query), client) { if case .power(let p) = $0 { p } else { nil } }.value
            if case .advance = request {
                guard on else { return .refused(.notOnStreamer) }
                let current = try await exchange(.input(.query), client) { if case .input(let n) = $0 { n } else { nil } }.value
                guard current == input else { return .refused(.notOnStreamer) }
            }
            if !on {
                try await send(.power(.on), client)
                _ = try await exchange(.power(.query), client) { if case .power(let p) = $0, p { p } else { nil } }
                return .refused(.ampStarting)
            }
            guard let reported = try? await transport.reader.freshDescription(),
                  PlayPolicy.accepts(reported.modelName, names: rendererModelNames) else { return .refused(.rendererUnconfirmed) }
            let baseline = try await readVolume(client)
            let muted = try await exchange(.mute(.query), client) { if case .mute(let m) = $0 { m } else { nil } }.value
            await open(Window(accepted: baseline.value, muted: muted), after: baseline.index, client: client)
            var v = baseline.value
            guard v <= ceiling else { throw Abort(reason: .aboveCeiling) }
            let current = try await exchange(.input(.query), client) { if case .input(let n) = $0 { n } else { nil } }.value
            if current != input {
                _ = try await exchange(.input(.set(input)), client) { if case .input(let n) = $0, n == input { n } else { nil } }
                try checkpoint()
                v = try await readVolume(client).value
                _ = try await exchange(.mute(.query), client) { if case .mute(let m) = $0 { m } else { nil } }
                try checkpoint()
                guard v <= ceiling else { throw Abort(reason: .aboveCeiling) }
            }
            if case .resume = request {
                let uri = try await transport.reader.mediaInfo().currentURI
                await ledger.observe(currentURI: uri)
                guard uri != nil else { throw Abort(reason: .nothingToResume) }
                own = await ledger.ownSession(for: uri)
            }
            try await sync(v, transport, client)
            switch request {
            case .push(let uri, let metadata), .advance(let uri, let metadata):
                let permit = mint()
                await ledger.record(uri, permit: permit)
                own = await ledger.ownSession(for: uri)
                try checkpoint()
                try await transport.setURI(uri, metadata: metadata, permit: permit)
                try checkpoint()
            case .resume:
                break
            }
            var again = try await readVolume(client).value
            try checkpoint()
            if again != v {
                let lower = min(v, again)
                try await sync(lower, transport, client)
                again = try await readVolume(client).value
                try checkpoint()
                guard again == lower else { throw Abort(reason: .volumeMoved) }
                v = lower
            }
            played = true
            try await transport.play(permit: mint())
            try checkpoint()
            let cap = ContinuousClock.now + timing.playingCap
            var playing = false
            while ContinuousClock.now < cap {
                if (try? await transport.reader.transportInfo().state) == .playing { playing = true; break }
                try await watch(timing.pollInterval)
            }
            try checkpoint()
            guard playing else { throw Abort(reason: .neverPlaying) }
            try await watch(timing.postPlayingWatch)
            await settleRestores()
            try checkpoint()
            return .played
        } catch let abort as Abort {
            return await finish(abort.reason, own: own, played: played, transport: transport, client: client)
        } catch {
            return await finish(.rendererFailed, own: own, played: played, transport: transport, client: client)
        }
    }

    /// Renderer volume to `volume`, then read back; a different read-back refuses.
    private func sync(_ volume: Int, _ transport: RendererTransport, _ client: AmpClient) async throws {
        try checkpoint()
        try await transport.setVolume(volume, permit: mint())
        try checkpoint()
        guard try await transport.reader.volume() == volume else { throw Abort(reason: .syncFailed) }
        try checkpoint()
    }

    /// The end of every refused or latched start: own stream stopped (then the post-stop watch), a foreign stream the
    /// app resumed paused, and the latch set when the window saw an excursion.
    private func finish(_ reason: PlayRefusal, own: OwnSession?, played: Bool, transport: RendererTransport,
                        client: AmpClient) async -> PlayOutcome {
        await settleRestores()
        if let own {
            window?.volumeRestores = 1
            window?.muteRestores = 1
            try? await transport.stop(own)
            await ledger.clear()
            await reevaluateLatest(client: client)
            try? await Task.sleep(for: timing.postStopWatch)
        } else if played {
            try? await transport.pause()
        }
        await settleRestores()
        let seen = window?.excursion
        // CRITICAL: close the window before the next suspension, so no restore can start that the pump's cancel would cut.
        window = nil
        if let excursion = seen {
            latchedHere = true
            await persistLatch(excursion)
            return .latched(excursion)
        }
        return .refused(reason)
    }

    // MARK: The window

    private func open(_ newWindow: Window, after index: Int, client: AmpClient) async {
        window = newWindow
        for event in events.dropFirst(index + 1) { await evaluate(event, client: client) }
    }

    private func ingest(_ event: AmpEvent, run: Int, client: AmpClient) async {
        guard run == generation else { return }
        events.append(event)
        await evaluate(event, client: client)
    }

    /// An upward move above what the window accepts is an excursion: restored once at once; anything else is accepted.
    private func evaluate(_ event: AmpEvent, client: AmpClient) async {
        guard let window else { return }
        switch event {
        case .volume(let n):
            let allowed = max(window.accepted, window.noted ?? window.accepted)
            guard n > allowed else { window.accepted = n; return }
            if window.excursion == nil { window.excursion = .volumeUp }
            guard window.volumeRestores > 0 else { return }
            window.volumeRestores -= 1
            let back = window.accepted
            await restore { try await client.setVolume(back) }
        case .mute(let m):
            guard window.mutedAtStart, !m else { return }
            if window.excursion == nil { window.excursion = .unmuted }
            guard window.muteRestores > 0 else { return }
            window.muteRestores -= 1
            await restore { try await client.setMute(true) }
        default:
            break
        }
    }

    /// Sends one restore write in a task of its own, so cancelling the event pump (end of a start) or the caller
    /// cannot cut it while `AmpClient` paces it; `settleRestores` waits for it before the IP session closes.
    private func restore(_ write: @escaping @Sendable () async throws -> Void) async {
        restoresInFlight += 1
        // CRITICAL: unstructured, so the pump's cancellation never reaches the paced write.
        await Task { try? await write() }.value
        restoresInFlight -= 1
    }

    /// Evaluates the last volume and mute seen again, so a move that arrived while the restore budget was spent (just
    /// before the post-stop grant) is restored now rather than dropped.
    private func reevaluateLatest(client: AmpClient) async {
        if let volume = events.last(where: { if case .volume = $0 { true } else { false } }) { await evaluate(volume, client: client) }
        if let mute = events.last(where: { if case .mute = $0 { true } else { false } }) { await evaluate(mute, client: client) }
        await settleRestores()
    }

    /// Waits (bounded by `freshRead`) until no restore write is still being paced out.
    private func settleRestores() async {
        let deadline = ContinuousClock.now + timing.freshRead
        while restoresInFlight > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func checkpoint() throws {
        if let excursion = window?.excursion { throw Abort(reason: excursion) }
    }

    /// Sleeps `duration` in short steps, leaving at once when the window sees an excursion.
    private func watch(_ duration: Duration) async throws {
        let end = ContinuousClock.now + duration
        while ContinuousClock.now < end {
            try checkpoint()
            try? await Task.sleep(for: min(.milliseconds(10), end - ContinuousClock.now))
        }
        try checkpoint()
    }

    // MARK: IP reads

    private func readVolume(_ client: AmpClient) async throws -> (value: Int, index: Int) {
        try await exchange(.volume(.query), client) { if case .volume(let v) = $0 { v } else { nil } }
    }

    /// Sends `command` and returns the first matching event received after it was sent, with its index in `events`.
    private func exchange<T>(_ command: Command, _ client: AmpClient,
                             _ match: (AmpEvent) -> T?) async throws -> (value: T, index: Int) {
        let mark = events.count
        try await send(command, client)
        let deadline = ContinuousClock.now + timing.freshRead
        while true {
            if let i = events.indices.dropFirst(mark).first(where: { match(events[$0]) != nil }), let value = match(events[i]) {
                return (value, i)
            }
            guard ContinuousClock.now < deadline else { throw Abort(reason: .ampUnreachable) }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func send(_ command: Command, _ client: AmpClient) async throws {
        do { try await client.send(command) } catch { throw Abort(reason: .ampUnreachable) }
    }

    // MARK: Permits and the in-flight gate

    private func mint() -> PlayPermit {
        minted += 1
        return PlayPermit(sequence: minted)
    }

    private func acquire() async {
        guard inFlight else { inFlight = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { inFlight = false } else { waiting.removeFirst().resume() }
    }

    private func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18
    }
}
