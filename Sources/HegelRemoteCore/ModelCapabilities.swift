// ModelCapabilities.swift: per-model UI capability data. The views read this; they never branch on a model.
//
// Purpose: HegelKit's `AmpModel` holds the protocol-side table (names, aliases, inputs). This adds what the
//   app needs to lay out controls for a model: which controls exist, the volume range, support level and notes.
//   Adding H390/H190/H95/Röst support later is a change to this table, not to a view. The streamer row is data
//   too: `.automatic` on a model's streamer input resolves through `StreamerSpec` to the read-only amp-streamer target,
//   and `StreamerSpec.playVolume` is the play guard's policy, looked up only by `exactMatch` (no H590 fallback).
//   `StreamerSpec.sinkProtocolInfo` is the library's fallback sink when the live read fails,
//   and `rendererModelNames`, which the play guard requires of the renderer at every start.
// Context: every Hegel IP-control sheet in our sources exposes the same five commands (p/i/v/m/r), so all
//   models get the same controls; only the H590 was verified against a live amp. The others are listed as
//   "untested" so the picker can show them, and the UI says so. The streamer row's `playVolume` is measured per model
//   (H590: `followsAtSet`, Docs/protocol.md).
// Dependencies: HegelProtocol (AmpModel), PlaybackTarget.
import Foundation
import HegelProtocol

public enum AmpControl: String, Sendable, Codable, CaseIterable {
    case power, volume, mute, input
}

public enum SupportLevel: String, Sendable, Codable {
    /// Verified against a real unit.
    case verified
    /// From the control sheet only; expected to work, never tried.
    case untested
}

/// What a Play on the amp's renderer does to the amp's volume (measured per model at the sitting, WS9). The play guard
/// syncs before every Play whatever the value; the value only gates whether it may run: `.unsafe` never, `.unmeasured`
/// only while the user switched experimental streamer playback on for this session.
/// - `inert`: UPnP volume never moves the amp.
/// - `followsAtPlay`: Play sets the amp to the UPnP volume.
/// - `followsAtSet`: a UPnP `SetVolume(n)` sets the amp to n at once (offset 0; a measured offset other than 0 is
///   `.unsafe`), which does not exclude a move at Play.
/// - `unsafe`: never play.
public enum UPnPVolumeBehaviour: String, Sendable, Codable, CaseIterable {
    case unmeasured, inert, followsAtPlay, followsAtSet, unsafe
}

/// The amp's own UPnP renderer and AirPlay `/info` (H590 values observed live, Docs/capabilities.md). `input` is the
/// amp input the streamer feeds; `playVolume` is read by the play guard only on an exact model-id match (C7).
public struct StreamerSpec: Hashable, Sendable {
    public let input: Int
    public let descriptionPort: Int
    public let descriptionPath: String
    public let airPlayInfoPort: Int
    public let playVolume: UPnPVolumeBehaviour
    /// The renderer's `GetProtocolInfo` Sink as recorded in Docs/capabilities.md §2 (mimes and rates [L 2026-12-17];
    /// the fourth field and parameter spelling are not recorded), used only when the live read fails.
    public let sinkProtocolInfo: [String]
    /// The renderer description `modelName` values this row accepts, exact after trimming (H590: `H590` in live captures A
    /// and B [L 2026-12-17/18]); empty accepts none, so the play guard refuses (#67).
    public let rendererModelNames: Set<String>

    public init(input: Int, descriptionPort: Int, descriptionPath: String, airPlayInfoPort: Int,
                playVolume: UPnPVolumeBehaviour = .unmeasured, sinkProtocolInfo: [String] = [],
                rendererModelNames: Set<String> = []) {
        self.input = input
        self.descriptionPort = descriptionPort
        self.descriptionPath = descriptionPath
        self.airPlayInfoPort = airPlayInfoPort
        self.playVolume = playVolume
        self.sinkProtocolInfo = sinkProtocolInfo
        self.rendererModelNames = rendererModelNames
    }
}

extension StreamerSpec {
    /// S6: on a loopback host port 7000 is this Mac's own AirPlay receiver, so no `/info` URL there.
    public func target(ampHost: String) -> PlaybackTarget {
        let bare = ampHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let host = bare.contains(":") ? "[\(bare)]" : bare
        let info = Self.isLoopback(bare) ? nil : "http://\(host):\(airPlayInfoPort)/info"
        return .ampStreamer(descriptionURL: "http://\(host):\(descriptionPort)\(descriptionPath)", airPlayInfoURL: info)
    }

    /// Loopback or the unspecified address, in any spelling: `localhost` (trailing dot too), 127.x, 0.0.0.0, and any
    /// IPv6 form of ::1, ::, or an IPv4-mapped 127.x or 0.0.0.0. Hosts that do not parse as an address are not loopback.
    static func isLoopback(_ host: String) -> Bool {
        var h = host.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        if let zone = h.firstIndex(of: "%") { h = String(h[..<zone]) }
        if h == "localhost" { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, h, &v4) == 1 {
            let first = UInt32(bigEndian: v4.s_addr) >> 24
            return first == 127 || v4.s_addr == 0
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, h, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        let zeros = b[0..<10].allSatisfy { $0 == 0 }
        if zeros && b[10] == 0 && b[11] == 0 { return b[12..<15].allSatisfy { $0 == 0 } && (b[15] == 0 || b[15] == 1) }
        return zeros && b[10] == 0xff && b[11] == 0xff && (b[12] == 127 || b[12..<16].allSatisfy { $0 == 0 })
    }
}

public struct ModelCapabilities: Hashable, Sendable {
    public let modelID: String
    public let controls: Set<AmpControl>
    public let volumeRange: ClosedRange<Int>
    public let support: SupportLevel
    public let notes: String
    /// The amp's own streamer; nil where unmeasured.
    public let streamer: StreamerSpec?

    public func supports(_ control: AmpControl) -> Bool { controls.contains(control) }

    static let allControls: Set<AmpControl> = Set(AmpControl.allCases)

    /// The table. Order = the order the model picker shows.
    ///
    /// H590 streamer: measured [L 2026-12-19] on firmware p5123.32.1 / sourceVersion 366.0 (see Docs/protocol.md): one
    /// downward SetVolume sample (15 to 12, the amp moved before the SOAP reply). Not measured: an upward SetVolume, Play
    /// with U ≠ I, the delay of a Play-time move, unmute by SetVolume, commands in standby, any other firmware.
    public static let all: [ModelCapabilities] = [
        ModelCapabilities(
            modelID: AmpModel.h590.id, controls: allControls, volumeRange: 0...100, support: .verified,
            notes: "Verified live (2026-11). Inputs 1-12; 12 = Network. Volume is 0-100 %; the amp may round when a max-volume limit is set. Streamer volume measured on firmware p5123.32.1 (2026-12).",
            streamer: StreamerSpec(
                input: 12, descriptionPort: 38400, descriptionPath: "/description.xml", airPlayInfoPort: 7000,
                playVolume: .followsAtSet,
                sinkProtocolInfo: [
                    "http-get:*:audio/flac:*", "http-get:*:audio/x-flac:*", "http-get:*:audio/wav:*", "http-get:*:audio/x-wav:*",
                    "http-get:*:audio/L16;rate=44100;channels=1:*", "http-get:*:audio/L16;rate=44100;channels=2:*",
                    "http-get:*:audio/L16;rate=48000;channels=1:*", "http-get:*:audio/L16;rate=48000;channels=2:*",
                    "http-get:*:audio/mpeg:*", "http-get:*:audio/mp4:*", "http-get:*:audio/vnd.dlna.adts:*",
                    "http-get:*:audio/3gpp:*", "http-get:*:audio/x-ms-wma:*", "http-get:*:application/ogg:*",
                ], rendererModelNames: ["H590"])),
        ModelCapabilities(
            modelID: AmpModel.h390.id, controls: allControls, volumeRange: 0...100, support: .untested,
            notes: "Same IP commands per Hegel's sheet (2024). Inputs 1-10. Not tried on a real unit.", streamer: nil),
        ModelCapabilities(
            modelID: AmpModel.h190.id, controls: allControls, volumeRange: 0...100, support: .untested,
            notes: "Same IP commands per Hegel's sheet (2024). Inputs 1-9 (H190V discovers as H190). Not tried on a real unit.", streamer: nil),
        ModelCapabilities(
            modelID: AmpModel.h120.id, controls: allControls, volumeRange: 0...100, support: .untested,
            notes: "Same IP commands per Hegel's sheet (2024). Inputs 1-9. Not tried on a real unit.", streamer: nil),
        ModelCapabilities(
            modelID: AmpModel.h95.id, controls: allControls, volumeRange: 0...100, support: .untested,
            notes: "Same IP commands per Hegel's sheet (2024). Inputs 1-8. Not tried on a real unit.", streamer: nil),
        ModelCapabilities(
            modelID: AmpModel.rost.id, controls: allControls, volumeRange: 0...100, support: .untested,
            notes: "No input table in our sources: inputs show as numbers 1-12. Not tried on a real unit.", streamer: nil),
    ]

    public static func capabilities(for modelID: String) -> ModelCapabilities {
        all.first { $0.modelID == modelID.lowercased() } ?? all[0]
    }

    /// The row whose id is exactly `modelID`, with no fallback: the play guard's policy never comes from the H590 row
    /// that `capabilities(for:)` returns for an unknown id (C7).
    public static func exactMatch(_ modelID: String?, in table: [ModelCapabilities] = all) -> ModelCapabilities? {
        guard let modelID else { return nil }
        return table.first { $0.modelID == modelID }
    }

    /// What `.automatic` means for `input` on this model: the amp's streamer on its streamer input, else nothing.
    public func automaticTarget(input: Int, ampHost: String?) -> PlaybackTarget? {
        guard let streamer, streamer.input == input,
              let host = ampHost?.trimmingCharacters(in: .whitespaces), !host.isEmpty else { return nil }
        return streamer.target(ampHost: host)
    }

    public var model: AmpModel { AmpModel.model(id: modelID) ?? .h590 }

    /// Picker label: "H390 (untested)".
    public var pickerLabel: String {
        support == .verified ? model.displayName : "\(model.displayName) (untested)"
    }
}
