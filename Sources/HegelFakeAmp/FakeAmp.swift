// FakeAmp.swift: in-process emulation of a Hegel amp (NWListener on 127.0.0.1).
//
// Purpose: a stand-in for the real H590 in unit tests (HegelKit and the app) and for interactive development
//   through the `fakeamp` executable, so the owner's amp is never driven by tests or by a half-built UI.
// Context: Apple-only (Network.framework). Development-only library; the apps never link it.
// Mirrors the behaviour verified on a real H590: several simultaneous clients, every state reply broadcast
// to ALL clients, replies to one read concatenated into one write, `-e.1` for anything malformed (including a
// packet preceded by LF), still answers while powered off. The `r` timer is stored and echoed, never enforced
// (the echo format for a set is an assumption). All state is touched only on `queue`. Every processed packet, reply and
// state change is appended to `events` (an `EventLog`, shared with `FakeRenderer`); packet observers run on the serial
// `callbacks` queue, never on `queue`, so an observer may call back into FakeAmp.
import Foundation
import Network

public final class FakeAmp: @unchecked Sendable {
    public struct Snapshot: Equatable, Sendable {
        public var power = true, input = 12, volume = 33, mute = false, timer = "~"
        public init() {}
    }

    private let queue = DispatchQueue(label: "FakeAmp")
    private var listener: NWListener!
    private var clients: [ObjectIdentifier: (conn: NWConnection, buffer: [UInt8])] = [:]
    private var snap = Snapshot()
    private var log: [String] = []
    private let callbacks = DispatchQueue(label: "FakeAmp.callbacks")
    private var packetObserver: (@Sendable (String) -> Void)?
    public let events: EventLog
    public private(set) var port: UInt16 = 0
    private var _picky = false

    private init(events: EventLog) { self.events = events }

    /// Emulates the real amp's measured quirk: of the packets arriving in one read, only the first is processed.
    public var dropsBackToBackPackets: Bool {
        get { queue.sync { _picky } }
        set { queue.sync { _picky = newValue } }
    }

    /// Starts listening on 127.0.0.1. `port` 0 (the default, for tests) picks an ephemeral port; `fakeamp` uses 50001.
    public static func start(port requestedPort: UInt16 = 0, events: EventLog = EventLog()) async throws -> FakeAmp {
        let amp = FakeAmp(events: events)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        amp.listener = try NWListener(using: params)
        amp.listener.newConnectionHandler = { conn in amp.accept(conn) }
        let port: UInt16 = try await withCheckedThrowingContinuation { c in
            let once = NSLock()
            nonisolated(unsafe) var done = false
            amp.listener.stateUpdateHandler = { state in
                once.lock(); defer { once.unlock() }
                guard !done else { return }
                switch state {
                case .ready: done = true; c.resume(returning: amp.listener.port?.rawValue ?? 0)
                case .failed(let e): done = true; c.resume(throwing: e)
                default: break
                }
            }
            amp.listener.start(queue: amp.queue)
        }
        amp.port = port
        return amp
    }

    public func stop() {
        queue.sync {
            listener.cancel()
            for c in clients.values { c.conn.cancel() }
            clients.removeAll()
        }
    }

    // MARK: Test hooks

    public var snapshot: Snapshot { queue.sync { snap } }
    public var receivedPackets: [String] { queue.sync { log } }
    public var clientCount: Int { queue.sync { clients.count } }

    /// Closes every client connection; the listener stays up so clients can reconnect.
    public func dropAllClients() {
        queue.sync {
            for c in clients.values { c.conn.cancel() }
            clients.removeAll()
        }
    }

    /// A front-panel change: mutate state and broadcast it, as the real amp does.
    public func frontPanel(volume: Int) {
        queue.sync {
            snap.volume = volume
            frontPanelChange("-v.\(volume)")
        }
    }

    public func frontPanel(input: Int) {
        queue.sync {
            snap.input = input
            frontPanelChange("-i.\(input)")
        }
    }

    public func frontPanel(power: Bool) {
        queue.sync {
            snap.power = power
            frontPanelChange("-p.\(power ? 1 : 0)")
        }
    }

    public func frontPanel(mute: Bool) {
        queue.sync {
            snap.mute = mute
            frontPanelChange("-m.\(mute ? 1 : 0)")
        }
    }

    /// The streamer (the renderer inside the amp) moved the volume: clamp to 0...100, set, log and broadcast.
    public func streamerSetVolume(_ volume: Int) {
        queue.sync {
            snap.volume = min(100, max(0, volume))
            announce("streamer", "-v.\(snap.volume)")
        }
    }

    /// Observes every packet the amp processed successfully and every front-panel change (as its packet line, e.g.
    /// `-i.12`), on a serial queue other than the amp's own. A streamer volume move is not observed.
    public func setPacketObserver(_ observer: (@Sendable (String) -> Void)?) {
        queue.sync { packetObserver = observer }
    }

    /// Lines received so far, oldest first; cleared by `clearLog()`.
    public func clearLog() { queue.sync { log.removeAll() } }

    // MARK: Connection handling

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        clients[id] = (conn, [])
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.remove(id) }
            if case .cancelled = state { self?.remove(id) }
        }
        conn.start(queue: queue)
        receive(conn)
    }

    private func remove(_ id: ObjectIdentifier) { clients.removeValue(forKey: id) }

    private func receive(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { handle([UInt8](data), from: conn) }
            if error != nil || isComplete { conn.cancel() } else { receive(conn) }
        }
    }

    private func handle(_ bytes: [UInt8], from conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        guard var entry = clients[id] else { return }
        entry.buffer += bytes
        var broadcastOut = ""
        var errorOut = ""
        var processed = 0
        while let cr = entry.buffer.firstIndex(of: 0x0D) {
            let text = String(decoding: entry.buffer[..<cr], as: UTF8.self)
            entry.buffer.removeSubrange(...cr)
            if _picky && processed >= 1 { continue }
            processed += 1
            log.append(text)
            events.append(.amp, .received, text)
            if let reply = apply(text) {
                broadcastOut += reply
                for line in reply.split(separator: "\r") { events.append(.amp, .sent, String(line)) }
                if let observer = packetObserver {
                    // CRITICAL: observers run on callbacks, never on queue: an observer that calls back into FakeAmp would deadlock.
                    callbacks.async { observer(text) }
                }
            } else {
                errorOut += "-e.1\r"
                events.append(.amp, .sent, "-e.1")
            }
        }
        clients[id] = entry
        if !broadcastOut.isEmpty { broadcast(broadcastOut) }
        if !errorOut.isEmpty { conn.send(content: Data(errorOut.utf8), completion: .idempotent) }
    }

    /// A front-panel change: announced like any change, then passed to the packet observer, as a received packet is;
    /// callers hold `queue`.
    private func frontPanelChange(_ line: String) {
        announce("frontPanel", line)
        if let observer = packetObserver {
            // CRITICAL: observers run on callbacks, never on queue: an observer that calls back into FakeAmp would deadlock.
            callbacks.async { observer(line) }
        }
    }

    /// Logs a change and its broadcast line, then broadcasts; callers hold `queue`.
    private func announce(_ origin: String, _ line: String) {
        events.append(.amp, .changed, "\(origin) \(line)")
        events.append(.amp, .sent, line)
        broadcast(line + "\r")
    }

    private func broadcast(_ text: String) {
        for c in clients.values { c.conn.send(content: Data(text.utf8), completion: .idempotent) }
    }

    /// Applies one packet (no CR). Returns the reply, or nil for an invalid packet.
    private func apply(_ text: String) -> String? {
        // Strict grammar: exactly `-<letter>.<param>`; a leading LF (or any noise) is invalid.
        let c = Array(text)
        guard c.count >= 4, c[0] == "-", c[2] == "." else { return nil }
        let param = String(c[3...])
        switch c[1] {
        case "p":
            switch param {
            case "1": snap.power = true
            case "0": snap.power = false
            case "t": snap.power.toggle()
            case "?": break
            default: return nil
            }
            return "-p.\(snap.power ? 1 : 0)\r"
        case "m":
            switch param {
            case "1": snap.mute = true
            case "0": snap.mute = false
            case "t": snap.mute.toggle()
            case "?": break
            default: return nil
            }
            return "-m.\(snap.mute ? 1 : 0)\r"
        case "v":
            if let n = Int(param), (0...100).contains(n) { snap.volume = n }
            else if param == "u" { snap.volume = min(100, snap.volume + 1) }
            else if param == "d" { snap.volume = max(0, snap.volume - 1) }
            else if param != "?" { return nil }
            return "-v.\(snap.volume)\r"
        case "i":
            if let n = Int(param), (1...12).contains(n) { snap.input = n }
            else if param != "?" { return nil }
            return "-i.\(snap.input)\r"
        case "r":
            if param != "?" { snap.timer = param }
            return "-r.\(snap.timer)\r"
        default:
            return nil
        }
    }
}
