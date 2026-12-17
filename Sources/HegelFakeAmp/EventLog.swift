// EventLog.swift: one ordered log of what the fake devices received, sent and changed.
//
// Purpose: tests and `fakeamp` assert on the order of events across `FakeAmp` and `FakeRenderer` (for example "the
//   renderer received Play, then the amp's volume changed, then the renderer replied"). Both fakes append to one shared
//   log. Entry order is the order the fakes changed state, across both devices: each fake appends inside the step that
//   changes its state.
// Context: development only; thread-safe (NSLock). Text formats are the contract that later renderer-driver, volume-guard
//   and queue tests assert on:
//   - amp `received`: the packet without CR (`-v.?`), every processed packet; packets dropped by
//     `dropsBackToBackPackets` are not logged.
//   - amp `sent`: each reply line without CR (`-v.33`, `-e.1`), right after its `received` entry; for a front-panel or
//     streamer change, right after its `changed` entry.
//   - amp `changed`: `frontPanel -v.40`, `frontPanel -i.3`, `frontPanel -p.0`, `frontPanel -m.1`, `streamer -v.20`.
//   - renderer `received`: the action, then ` <Name>=<value>` per argument in request order, values decoded once
//     (`SetVolume InstanceID=0 Channel=Master DesiredVolume=40`).
//   - renderer `sent`: `<Action>Response` then ` <Name>=<value>` per reply argument in template order
//     (`GetVolumeResponse CurrentVolume=20`); a fault: `<Action> fault <code>`; a non-SOAP reject:
//     `http <status> <method> <path>`.
//   - renderer `changed`: `state <STATE>` on every transport state change, `volume <n>` on a UPnP volume change,
//     `uri <uri>` on SetAVTransportURI.
// Dependencies: Foundation.
import Foundation

public final class EventLog: @unchecked Sendable {
    public enum Source: String, Sendable { case amp, renderer }
    public enum Kind: String, Sendable { case received, sent, changed }

    public struct Entry: Equatable, Sendable {
        public let source: Source
        public let kind: Kind
        public let text: String
        public var line: String { "\(source.rawValue) \(kind.rawValue) \(text)" }
    }

    private let lock = NSLock()
    private var items: [Entry] = []

    public init() {}

    public func append(_ source: Source, _ kind: Kind, _ text: String) {
        lock.lock(); defer { lock.unlock() }
        items.append(Entry(source: source, kind: kind, text: text))
    }

    public var entries: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return items
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        items.removeAll()
    }

    /// Index of the first entry with exactly this text.
    public func index(_ source: Source, _ kind: Kind, _ text: String) -> Int? {
        entries.firstIndex { $0.source == source && $0.kind == kind && $0.text == text }
    }

    /// Index of the first entry whose text starts with `prefix`.
    public func index(_ source: Source, _ kind: Kind, prefix: String) -> Int? {
        entries.firstIndex { $0.source == source && $0.kind == kind && $0.text.hasPrefix(prefix) }
    }
}
