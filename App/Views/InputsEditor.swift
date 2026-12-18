// InputsEditor.swift: per-input settings: enabled, name, playback choice.
//
// Purpose: edits `InputSetting` rows through SettingsStore.update(_:). The playback editor offers Automatic, None and only
//   the target kinds this platform can drive (PlaybackTarget.Kind.availableHere); `PlaybackChoiceForm` maps fields to a choice.
// Dependencies: SwiftUI, Core.
import HegelRemoteCore
import SwiftUI

struct InputsEditor: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        Form {
            Section {
                ForEach(settings.inputs) { item in
                    NavigationLink {
                        InputDetailEditor(item: item)
                    } label: {
                        HStack {
                            Text("\(item.number)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary).frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                if item.isRenamed || item.playback.caption != nil {
                                    Text([item.isRenamed ? item.defaultName : nil, item.playback.caption]
                                        .compactMap { $0 }.joined(separator: " · "))
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Toggle("Enabled", isOn: Binding(
                                get: { item.isEnabled },
                                set: { settings.update(setting(for: item, isEnabled: $0)) }))
                                .labelsHidden()
                        }
                    }
                }
            } footer: {
                Text("Disabled inputs are hidden from the remote and from Siri. \(settings.model.displayName): \(settings.inputs.count) inputs.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Inputs")
    }

    private func setting(for item: InputItem, isEnabled: Bool) -> InputSetting {
        InputSetting(number: item.number, name: item.isRenamed ? item.name : nil, isEnabled: isEnabled,
                     playback: item.playback)
    }
}

struct InputDetailEditor: View {
    @Environment(SettingsStore.self) private var settings
    let item: InputItem

    @State private var name: String = ""
    @State private var enabled = true
    @State private var form = PlaybackChoiceForm(.automatic)

    var body: some View {
        Form {
            Section("Input \(item.number) · \(item.defaultName)") {
                TextField("Name", text: $name, prompt: Text(item.defaultName))
                Toggle("Enabled", isOn: $enabled)
            }
            Section {
                Picker("Playback target", selection: $form.tag) {
                    Text("Automatic").tag(PlaybackChoiceForm.automaticTag)
                    Text("None").tag(PlaybackChoiceForm.noTargetTag)
                    ForEach(PlaybackTarget.Kind.availableHere) { k in Text(k.displayName).tag(k.rawValue) }
                }
                if form.tag == PlaybackTarget.Kind.plexamp.rawValue {
                    TextField("Plexamp host (e.g. 192.168.1.50)", text: $form.host)
                        .autocorrectionDisabled()
                    TextField("Port", text: $form.port)
                }
                if form.tag == PlaybackTarget.Kind.ampStreamer.rawValue {
                    TextField("Description URL (e.g. http://192.168.1.20:38400/description.xml)", text: $form.descriptionURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    TextField("AirPlay /info URL (optional)", text: $form.airPlayInfoURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                }
            } header: {
                Text("Playback")
            } footer: {
                Text("The Hegel IP protocol has no transport commands, so Prev / Play / Next go to the device that feeds this input. Plexamp: its Plex Companion player API on port 32500. Automatic: the amplifier's own default for this input, where the app knows one. None: no Prev / Play / Next for this input. Amp streamer: read-only now-playing from a UPnP renderer; it sends no commands.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle(item.name)
        .onAppear(perform: load)
        .onChange(of: name) { save() }
        .onChange(of: enabled) { save() }
        .onChange(of: form) { save() }
    }

    private func load() {
        name = item.isRenamed ? item.name : ""
        enabled = item.isEnabled
        form = PlaybackChoiceForm(item.playback)
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        settings.update(InputSetting(number: item.number, name: trimmed.isEmpty ? nil : trimmed,
                                     isEnabled: enabled, playback: form.choice))
    }
}
