import SwiftUI

struct SettingsView: View {
    let player: DeckPlayer
    let importTracks: () -> Void
    let viewLibrary: () -> Void
    let pickRecordingFolder: () -> Void
    let openSampler: () -> Void
    var showSampler = false

    private var version: String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "Version \(version) (\($0))" } ?? "Version \(version)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section("Track library") {
                        HStack(spacing: 4) {
                            libraryAction("View library", icon: "music.note.list", action: viewLibrary)
                            libraryAction("Import tracks", icon: "folder.badge.plus", action: importTracks)
                                .accessibilityHint("Opens the Files folder picker.")
                        }
                    }

                    section("Deck layout") {
                        choices(
                            DeckPlayer.DeckLayout.allCases,
                            selected: player.showsTwoDecks ? .dual : .single,
                            title: { $0 == .single ? "Single deck" : "Dual deck" }
                        ) {
                            player.setDeckLayout($0)
                        }
                        .disabled(player.audioOutput == .wired)
                    }

                    section("Navigation") {
                        choices(DeckPlayer.NavigationStyle.allCases, selected: player.navigationStyle, title: { $0.rawValue }) {
                            player.setNavigationStyle($0)
                        }
                    }

                    section("Prevent Sleep") {
                        choices([true, false], selected: player.preventSleepEnabled, title: { $0 ? "On" : "Off" },
                                select: player.setPreventSleep)
                    }

                    section("Audio output") {
                        choices(
                            DeckPlayer.AudioOutput.allCases,
                            selected: player.audioOutput,
                            title: { $0.rawValue }
                        ) {
                            player.setAudioOutput($0)
                        }
                        .disabled(player.recorder.busy)
                    }

                    section("Sampler") {
                        libraryAction("Open Sampler", icon: "waveform", action: openSampler)
                        Text("Show Pads").font(Faceplate.label(11, weight: .semibold))
                        choices([true, false], selected: player.samplePads.visible, title: { $0 ? "Show" : "Hide" }) {
                            player.samplePads.visible = $0
                        }

                        Text("Pad USB Output").font(Faceplate.label(11, weight: .semibold))
                        choices([0, 1], selected: player.samplePads.channel, title: { "CH\($0 + 1)" }, select: player.setPadChannel)

                        HStack(spacing: 12) {
                            Text("Pad Level").font(Faceplate.label(11, weight: .semibold))
                            Slider(value: Binding(get: { player.samplePads.level }, set: player.setPadLevel))
                                .tint(Faceplate.orange)
                                .accessibilityLabel("Pad level")
                        }

                        if player.samplePads.slots.contains(where: { $0.filename != nil }) {
                            Menu {
                                ForEach(player.samplePads.slots.indices, id: \.self) { slot in
                                    if let name = player.samplePads.slots[slot].name {
                                        Button("Pad \(slot + 1) · \(name)", role: .destructive) { player.clearPad(slot) }
                                            .disabled(player.samplePads.slots[slot].loading)
                                    }
                                }
                            } label: {
                                Label("Clear Pad Assignment", systemImage: "xmark")
                                    .font(Faceplate.label(11, weight: .semibold))
                                    .frame(minHeight: 44)
                            }
                        }
                    }
                    .id("sampler")

                    section("Recording") {
                        let recorder = player.recorder
                        Text("Record Mode").font(Faceplate.label(11, weight: .semibold))
                        choices([true, false], selected: recorder.enabled, title: { $0 ? "On" : "Off" }) {
                            player.setRecordMode($0)
                        }
                        .disabled(recorder.busy)

                        Text("Format").font(Faceplate.label(11, weight: .semibold))
                        choices(SidekickRecorder.Format.allCases, selected: recorder.format, title: { $0.rawValue }) {
                            recorder.setFormat($0)
                        }
                        .disabled(recorder.busy)

                        Text("Save Folder").font(Faceplate.label(11, weight: .semibold))
                        HStack(spacing: 4) {
                            libraryAction("Choose folder", icon: "folder", action: pickRecordingFolder)
                            if recorder.folder != nil {
                                Button {
                                    try? recorder.setFolder(nil)
                                } label: {
                                    Text("Use default").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(SettingsKeyStyle())
                            }
                        }
                        .disabled(recorder.busy)
                        note(recorder.folderName)
                        if recorder.enabled {
                            note(recorder.status)
                            if let result = recorder.result, !recorder.busy { note(result) }
                        }
                    }

                    section("Quantize") {
                        choices([true, false], selected: player.quantizeEnabled, title: { $0 ? "On" : "Off" }) {
                            player.setQuantize($0)
                        }
                    }

                    section("Tempo range") {
                        choices(DeckPlayer.TempoRange.allCases, selected: player.tempoRange, title: { $0.label }) {
                            player.setTempoRange($0)
                        }
                    }

                    section("Auto Cue") {
                        choices([true, false], selected: player.autoCueEnabled, title: { $0 ? "On" : "Off" }) {
                            player.setAutoCue($0)
                        }
                    }

                    section("Playback mode") {
                        choices(DeckPlayer.PlaybackMode.allCases, selected: player.playbackMode, title: { $0.rawValue }) {
                            player.setPlaybackMode($0)
                        }
                    }

                    section("Load Lock") {
                        choices([true, false], selected: player.loadLockEnabled, title: { $0 ? "On" : "Off" }) {
                            player.setLoadLock($0)
                        }
                    }

                    section("Credits & notes") {
                        note("Audio stays in Files. K.O.—SEND saves track analysis and artwork on this device.")
                        note("Built with Apple’s SwiftUI and AVFoundation.")
                        Link(destination: URL(string: "https://sqlite.org/copyright.html")!) {
                            Label("SQLite · public-domain library", systemImage: "arrow.up.right")
                                .font(Faceplate.label(12, weight: .semibold))
                                .frame(minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .tint(Faceplate.ink)
                    }

                    Text(version)
                        .font(Faceplate.label(11))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .frame(maxWidth: 560)
                .padding(12)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                if showSampler { proxy.scrollTo("sampler", anchor: .top) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Faceplate.deckTitle(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 4)
                .overlay(alignment: .bottom) { Rectangle().fill(Faceplate.caseLine).frame(height: 1) }
            content()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func choices<Option: Hashable>(
        _ options: [Option], selected: Option, title: @escaping (Option) -> String,
        select: @escaping (Option) -> Void
    ) -> some View {
        HStack(spacing: 4) {
            ForEach(options, id: \.self) { option in
                Button {
                    select(option)
                } label: {
                    Text(title(option))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SettingsKeyStyle(selected: option == selected))
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(Faceplate.label(11))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func libraryAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(SettingsKeyStyle())
    }
}

struct SettingsKeyStyle: ButtonStyle {
    var selected = false
    var padPlayback: PadPlaybackFill?
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Faceplate.label(12, weight: .semibold))
            .textCase(.uppercase)
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background {
                Rectangle()
                    .fill(selected ? Faceplate.orange : Faceplate.key)
                    .overlay { padPlayback }
                    .opacity(configuration.isPressed || !isEnabled ? 0.65 : 1)
                    .padding(.vertical, 4)
            }
            .overlay {
                Rectangle()
                    .strokeBorder(Faceplate.caseLine)
                    .padding(.vertical, 4)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
