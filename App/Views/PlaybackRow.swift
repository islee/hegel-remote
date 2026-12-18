// PlaybackRow.swift: the now-playing card and the transport row for the current input's playback target.
//
// Purpose: the row renders `controller.playbackCommands` (one button per command the source can carry out; none
//   for a read-only source) and the card from `controller.nowPlaying`, with the caption naming the target.
//   No model branch, no network: Core decides what is shown, this only lays it out. Device text (title, artist,
//   album) is untrusted: it is shown as plain `String` values, never as localized keys or Markdown.
// Dependencies: SwiftUI, Core.
import HegelRemoteCore
import SwiftUI

struct PlaybackRow: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(AmpController.self) private var controller

    var body: some View {
        let skin = settings.skin
        let reason = controller.playbackUnavailableReason
        let playing = controller.playbackState?.isPlaying == true
        VStack(spacing: 6) {
            if let card = controller.nowPlaying {
                VStack(spacing: 2) {
                    if let title = card.title {
                        Text(verbatim: title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    }
                    if let subtitle = card.subtitle {
                        Text(verbatim: subtitle).font(.system(size: 13)).foregroundStyle(skin.muted).lineLimit(1)
                    }
                    if let detail = card.detail {
                        Text(verbatim: detail).font(.system(size: 12).monospacedDigit()).foregroundStyle(skin.muted).lineLimit(1)
                    }
                    if let chip = card.chip {
                        Text(verbatim: chip)
                            .font(.system(size: 12))
                            .foregroundStyle(skin.muted)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .overlay(Capsule().stroke(skin.muted))
                    }
                }
            }
            let commands = controller.playbackCommands
            if !commands.isEmpty {
                HStack(spacing: 18) {
                    ForEach(commands, id: \.self) { command in
                        button(command, playing: playing, skin: skin)
                    }
                }
            }
            Text(caption(reason: reason))
                .font(.system(size: 12))
                .foregroundStyle(skin.muted)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func button(_ command: PlaybackCommand, playing: Bool, skin: Skin) -> some View {
        switch command {
        case .previous:
            RoundIconButton(systemImage: "backward.end.fill", skin: skin, size: 52, enabled: controller.isConnected) {
                controller.playback(command)
            }
            .accessibilityLabel("Previous track")
        case .playPause:
            RoundIconButton(systemImage: playing ? "pause.fill" : "play.fill", skin: skin, size: 52, filled: true,
                            enabled: controller.isConnected) {
                controller.playback(command)
            }
            .accessibilityLabel("Play or pause")
        case .stop:
            RoundIconButton(systemImage: "stop.fill", skin: skin, size: 52, enabled: controller.isConnected) {
                controller.playback(command)
            }
            .accessibilityLabel("Stop playback")
        case .next:
            RoundIconButton(systemImage: "forward.end.fill", skin: skin, size: 52, enabled: controller.isConnected) {
                controller.playback(command)
            }
            .accessibilityLabel("Next track")
        }
    }

    private func caption(reason: String?) -> String {
        if let reason { return reason }
        guard let input = controller.currentInput, let target = controller.playbackTarget else { return "" }
        return "Playback via \(target.caption) (mapped to \(input.name))"
    }
}
