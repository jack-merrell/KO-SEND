import AVFoundation
import Combine
import SwiftUI

struct MemoScreen: View {
    let recorder: MemoRecorder
    let player: DeckPlayer
    @Binding var librarySample: URL?
    @Binding var confirmExit: Bool
    let sampleSaved: (URL) -> Void
    let close: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var editingName: Bool
    @State private var trim: ClosedRange<Double>?
    @State private var sampleName = ""
    @State private var savedClip: URL?
    @State private var replacingPad: Int?
    @State private var deletingTake = false
    @State private var assigning = false

    private var canEdit: Bool {
        !confirmExit && !assigning && !recorder.exportingSample && (recorder.state == .idle || recorder.state == .paused)
    }

    private var canAssign: Bool { canEdit && (librarySample != nil || trim != nil) }
    private var duration: Double {
        recorder.hasDraft ? recorder.capturedDuration : recorder.selected?.duration ?? 0
    }

    var body: some View {
        VStack(spacing: 5) {
            inputPanel
            HStack(spacing: 6) {
                takeList.frame(minWidth: 112, idealWidth: 144, maxWidth: 176)
                display.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            transport
            padStrip
            if let message = status {
                Text(message)
                    .font(Faceplate.label(10))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .task {
            await recorder.prepare()
            if librarySample == nil, trim == nil, let take = recorder.selected { prepareTrim(take) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await recorder.prepare() } }
        }
        .onReceive(Timer.publish(every: 0.06, on: .main, in: .common).autoconnect()) { _ in
            if recorder.playing { recorder.pollPlayback(on: player) }
            if recorder.state == .armed { recorder.pollWaitingLevel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task {
                await recorder.handleRouteChange(on: player,
                                                 deviceAttached: reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange)) { _ in
            Task { await recorder.handleRouteChange(on: player) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task {
                await recorder.handleRouteChange(on: player, inputInterrupted: type == AVAudioSession.InterruptionType.began.rawValue)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
            Task { await recorder.handleRouteChange(on: player, inputInterrupted: true) }
        }
        .onChange(of: trim) { _, _ in
            savedClip = nil
            if recorder.playing { recorder.stopPlayback(on: player) }
        }
        .onChange(of: sampleName) { _, _ in savedClip = nil }
        .onChange(of: recorder.state) { _, state in
            if state == .recording || state == .saving { trim = nil }
        }
    }

    private var takeList: some View {
        VStack(spacing: 0) {
            HStack {
                Faceplate.deckTitle("Takes")
                Spacer()
                if recorder.selected != nil, librarySample == nil, recorder.canBrowse {
                    Button {
                        recorder.stopPlayback(on: player)
                        deletingTake = true
                    } label: {
                        Image(systemName: "trash")
                            .frame(minWidth: 34, minHeight: 34)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete take")
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 34)
            .background(Faceplate.headerGray)
            Rectangle().fill(Faceplate.caseLine).frame(height: 1)
            if recorder.takes.isEmpty {
                Text("No takes yet")
                    .font(Faceplate.label(11))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(recorder.takes) { take in
                            let selected = take.id == recorder.selectedID && librarySample == nil
                            Button {
                                librarySample = nil
                                recorder.select(take, on: player)
                                prepareTrim(take)
                                deletingTake = false
                            } label: {
                                HStack(spacing: 4) {
                                    Text(take.name).lineLimit(1)
                                    Spacer(minLength: 0)
                                    Text(time(take.duration))
                                }
                                .font(Faceplate.label(10, weight: .semibold))
                                .padding(.horizontal, 7)
                                .frame(minHeight: 44)
                                .background(selected ? Faceplate.key : Faceplate.metal)
                                .overlay(alignment: .leading) {
                                    if selected { Rectangle().fill(Faceplate.orange).frame(width: 3) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            Rectangle().fill(Faceplate.caseLine.opacity(0.35)).frame(height: 1)
                        }
                    }
                }
            }
        }
        .overlay { Rectangle().strokeBorder(Faceplate.caseLine).allowsHitTesting(false) }
        .disabled(!recorder.canBrowse || !canEdit)
    }

    private var inputPanel: some View {
        HStack(spacing: 5) {
            HStack(spacing: 5) {
                ForEach(MemoRecorder.Source.allCases, id: \.self) { source in
                    Button(source.rawValue) { recorder.setSource(source) }
                        .buttonStyle(SettingsKeyStyle(selected: recorder.source == source))
                }
                if recorder.source == .usb {
                    Button("Start on Sound") { recorder.toggleAutoStart() }
                        .buttonStyle(SettingsKeyStyle(selected: recorder.autoStart))
                }
            }
            .disabled(recorder.state != .idle || !canEdit)

            if recorder.source == .usb, let name = recorder.inputName {
                Text(name.uppercased())
                    .font(Faceplate.label(10))
                    .lineLimit(1)
                    .accessibilityLabel("Audio device: \(name)")
            }
            Spacer(minLength: 0)
            padCountSelector
        }
    }

    private var padCountSelector: some View {
        HStack(spacing: 5) {
            Text("PADS").font(Faceplate.label(10, weight: .semibold))
                .accessibilityHidden(true)
            ForEach(SamplerPads.padCounts, id: \.self) { count in
                Button {
                    player.setPadCount(count)
                } label: {
                    Text("\(count)").frame(minWidth: 24)
                }
                .buttonStyle(SettingsKeyStyle(selected: player.samplePads.count == count))
                .accessibilityLabel("\(count) pads")
            }
        }
        .disabled(!canEdit || replacingPad != nil || deletingTake)
    }

    private var display: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                if trim != nil, canEdit {
                    TextField("Clip name", text: $sampleName)
                        .focused($editingName)
                        .submitLabel(.done)
                        .onChange(of: sampleName) { _, value in
                            if value.count > 18 { sampleName = String(value.prefix(18)) }
                        }
                        .textInputAutocapitalization(.words)
                        .accessibilityLabel("Clip name")
                } else {
                    Text(displayTitle).lineLimit(1)
                }
                Spacer(minLength: 0)
                if recorder.hasDraft, recorder.clipped {
                    Text("CLIP")
                        .foregroundStyle(Faceplate.orange)
                        .accessibilityLabel("Input clipping")
                }
                if let range = trim {
                    Text("\(time(range.lowerBound, precise: true)) – \(time(range.upperBound, precise: true))")
                        .font(Faceplate.label(10))
                        .monospacedDigit()
                } else if librarySample == nil {
                    Text(time(recorder.state == .recording ? recorder.capturedDuration : recorder.position, precise: true))
                        .monospacedDigit()
                }
            }
            .font(Faceplate.label(12, weight: .semibold))

            if recorder.state == .armed {
                ProgressView(value: recorder.waitingLevel)
                    .tint(Faceplate.tealBright)
                    .accessibilityLabel("Input level")
                    .frame(maxHeight: .infinity)
            } else {
                MemoTimeline(peaks: displayPeaks, progress: displayProgress,
                             duration: librarySample == nil ? duration : 0,
                             interactive: canEdit && librarySample == nil && duration > 0,
                             trim: $trim) { time in
                    recorder.seek(trim.map { min($0.upperBound, max(time, $0.lowerBound)) } ?? time)
                }
                .allowsHitTesting(canEdit)
            }
        }
        .foregroundStyle(Faceplate.screenInk)
        .padding(7)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Faceplate.screen)
    }

    private var displayTitle: String {
        if let librarySample { return SampleFiles.title(for: librarySample) }
        switch recorder.state {
        case .armed: return "WAITING FOR SOUND"
        case .recording: return recorder.isReplacing ? "REPLACING" : "RECORDING"
        case .paused: return recorder.playing ? "PLAYING" : "PAUSED"
        case .saving: return "SAVING"
        case .starting: return "PREPARING INPUT"
        case .idle: return recorder.selected?.name ?? "NEW TAKE"
        }
    }

    private var displayPeaks: [Float] {
        if librarySample != nil { return [] }
        if recorder.state == .paused, let draft = recorder.draft { return draft.peaks }
        if recorder.hasDraft {
            let peaks = recorder.livePeaks
            return Array(repeating: 0, count: max(0, 160 - peaks.count)) + peaks + Array(repeating: 0, count: 40)
        }
        return recorder.selected?.peaks ?? []
    }

    private var displayProgress: Double {
        if librarySample != nil { return 0 }
        if recorder.state == .recording { return 0.8 }
        return duration > 0 ? recorder.position / duration : 0
    }

    private var status: String? {
        if confirmExit { return "Save this take before leaving?" }
        if deletingTake { return "Delete this take?" }
        if let slot = replacingPad { return "Replace P\(slot + 1) · \(player.samplePads.slots[slot].name ?? "")?" }
        if let message = recorder.message, !message.isEmpty { return message }
        if recorder.permission == .denied { return "Allow microphone access in iOS Settings to record a take." }
        if !player.canUseMemoAudio { return player.memoAudioUnavailableMessage }
        if recorder.source == .usb, recorder.inputName == nil, !recorder.hasDraft {
            return "Connect a USB-C interface or the Sidekick."
        }
        return nil
    }

    @ViewBuilder private var transport: some View {
        HStack(spacing: 5) {
            if assigning || recorder.exportingSample {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityLabel("Saving clip")
            } else if confirmExit {
                key("Stay") { confirmExit = false }
                key("Discard") { leave(discard: true) }
                key("Save & Back", selected: true) { leave(discard: false) }
            } else if let slot = replacingPad {
                key("Cancel") { replacingPad = nil }
                key("Replace P\(slot + 1)", selected: true) {
                    replacingPad = nil
                    saveClip(to: slot)
                }
            } else if deletingTake {
                key("Cancel") { deletingTake = false }
                key("Delete Take") {
                    deletingTake = false
                    if let take = recorder.selected { recorder.delete(take, on: player) }
                    if let take = recorder.selected { prepareTrim(take) } else { trim = nil }
                }
            } else if recorder.state == .armed {
                key("Cancel") { Task { await recorder.finish(on: player, discard: true) } }
                key("Record Now", selected: true) { recorder.startNow() }
            } else if recorder.state == .recording {
                key("Pause") { recorder.togglePause() }
                key("Stop", selected: true, action: stopAndTrim)
            } else if recorder.state == .starting || recorder.state == .saving {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44)
            } else if librarySample != nil {
                key("Back to Takes") {
                    librarySample = nil
                    if let take = recorder.selected { prepareTrim(take) }
                }
            } else {
                if recorder.state == .idle {
                    key("● Record", selected: trim == nil) { start() }
                        .accessibilityLabel("Record")
                        .disabled(recorder.permission == .denied || recorder.inputUnavailable || !player.canUseMemoAudio)
                }
                if let range = trim {
                    key(recorder.playing ? "Pause" : "Audition", icon: recorder.playing ? "pause.fill" : "play.fill") {
                        if !recorder.playing { recorder.seek(range.lowerBound) }
                        recorder.togglePlayback(on: player, range: range)
                    }
                    .disabled(!player.canUseMemoAudio || recorder.preparingPlayback)
                    key("Save Clip") { saveClip(to: nil) }
                    if recorder.state == .paused { key("Done") { trim = nil } }
                } else if recorder.state == .paused {
                    let draftDuration = recorder.draft?.duration ?? 0
                    key(recorder.playing ? "Pause" : "Play") { recorder.togglePlayback(on: player) }
                        .disabled(draftDuration == 0 || recorder.preparingPlayback)
                    key("Replace") { recorder.replaceFromPlayhead() }
                        .disabled(draftDuration == 0 || recorder.preparingPlayback)
                    key("Trim") { prepareTrim(duration: draftDuration, name: "Clip") }
                        .disabled(draftDuration == 0)
                    key("Resume") { recorder.togglePause() }.disabled(recorder.draft == nil)
                    key("Stop", selected: true, action: stopAndTrim)
                }
            }
        }
        .frame(minHeight: 44)
    }

    private var padStrip: some View {
        let pads = player.samplePads
        return HStack(spacing: 5) {
            ForEach(pads.visibleSlots, id: \.self) { slot in
                let pad = pads.slots[slot]
                Button {
                    if pad.filename != nil { replacingPad = slot }
                    else { saveClip(to: slot) }
                } label: {
                    HStack(spacing: 4) {
                        Text("P\(slot + 1)")
                        Spacer(minLength: 0)
                        Text(pad.loading ? "Loading" : pad.name ?? "Empty")
                            .font(Faceplate.label(9)).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SettingsKeyStyle(selected: replacingPad == slot,
                                              padPlayback: PadPlaybackFill(pads: pads, slot: slot)))
                .disabled(!canAssign || pad.loading || deletingTake || replacingPad != nil)
                .accessibilityLabel("Assign clip to pad \(slot + 1), \(pad.name ?? "empty")")
            }
        }
    }

    private func start() {
        editingName = false
        savedClip = nil
        Task { await recorder.start(on: player) }
    }

    private func stopAndTrim() {
        Task {
            await recorder.finish(on: player)
            if let take = recorder.selected { prepareTrim(take) }
        }
    }

    private func leave(discard: Bool) {
        Task {
            await recorder.finish(on: player, discard: discard)
            confirmExit = false
            close()
        }
    }

    private func prepareTrim(_ take: MemoTake) {
        let suggested = take.name.hasPrefix("Take ") ? "Clip " + take.name.dropFirst(5) : take.name
        prepareTrim(duration: take.duration, name: suggested)
    }

    private func prepareTrim(duration: Double, name: String) {
        recorder.stopPlayback(on: player)
        trim = 0 ... duration
        sampleName = String(name.prefix(18))
        savedClip = nil
    }

    private func saveClip(to slot: Int?) {
        guard canAssign else { return }
        let existing = librarySample ?? savedClip
        let range = trim
        let name = sampleName
        assigning = true
        editingName = false
        recorder.message = nil
        Task {
            defer { assigning = false }
            var url = existing
            if url == nil, let range {
                url = await recorder.addSample(range: range, name: name, on: player)
                if let url {
                    savedClip = url
                    sampleSaved(url)
                }
            }
            guard let url else { return }
            if let slot {
                recorder.message = await player.assignPad(slot, to: url) ?? "P\(slot + 1) ready"
            } else {
                recorder.message = "Clip saved"
            }
        }
    }

    private func key(_ title: String, icon: String? = nil, selected: Bool = false,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let icon {
                    Label(title, systemImage: icon)
                } else {
                    Text(title)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(SettingsKeyStyle(selected: selected))
    }

    private func time(_ seconds: Double, precise: Bool = false) -> String {
        let duration = Duration.seconds(max(0, seconds))
        return duration.formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond
            : .minuteSecond(padMinuteToLength: 2, fractionalSecondsLength: precise ? 2 : 0)))
    }
}

private struct MemoTimeline: View {
    let peaks: [Float]
    let progress: Double
    let duration: Double
    let interactive: Bool
    @Binding var trim: ClosedRange<Double>?
    let seek: (Double) -> Void

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            ZStack(alignment: .leading) {
                Waveform(peaks: peaks, progress: progress, cueProgress: nil, duration: duration, beatGrid: nil, viewport: 0 ... 1)
                if interactive {
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("memoTimeline"))
                            .onChanged { value in seek(time(for: value.location.x, width: width)) })
                        .accessibilityLabel("Waveform position")
                        .accessibilityValue(Text(Duration.seconds(progress * duration).formatted(.time(pattern: .minuteSecond))))
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: seek(progress * duration + 1)
                            case .decrement: seek(progress * duration - 1)
                            @unknown default: break
                            }
                        }
                }
                if let trim, duration > 0 {
                    let start = trim.lowerBound / duration * width
                    let end = trim.upperBound / duration * width
                    Rectangle().fill(Faceplate.screen.opacity(0.72)).frame(width: start)
                        .allowsHitTesting(false)
                    Rectangle().fill(Faceplate.screen.opacity(0.72)).frame(width: width - end)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .allowsHitTesting(false)
                    handle(start: true, x: start, width: width, height: geometry.size.height)
                    handle(start: false, x: end, width: width, height: geometry.size.height)
                }
            }
            .coordinateSpace(name: "memoTimeline")
        }
    }

    private func handle(start: Bool, x: Double, width: Double, height: Double) -> some View {
        Rectangle().fill(Faceplate.orange)
            .frame(width: 3)
            .frame(width: 32, height: height)
            .contentShape(Rectangle())
            .position(x: x, y: height / 2)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("memoTimeline"))
                .onChanged { moveHandle(start: start, to: time(for: $0.location.x, width: width)) })
            .accessibilityLabel(start ? "Trim start" : "Trim end")
            .accessibilityAdjustableAction { direction in
                guard let trim else { return }
                let edge = start ? trim.lowerBound : trim.upperBound
                switch direction {
                case .increment: moveHandle(start: start, to: edge + 0.1)
                case .decrement: moveHandle(start: start, to: edge - 0.1)
                @unknown default: break
                }
            }
    }

    private func time(for x: Double, width: Double) -> Double { max(0, min(duration, x / width * duration)) }

    private func moveHandle(start: Bool, to time: Double) {
        guard let range = trim else { return }
        let minimum = min(0.05, duration)
        if start {
            trim = max(0, min(time, range.upperBound - minimum)) ... range.upperBound
        } else {
            trim = range.lowerBound ... min(duration, max(time, range.lowerBound + minimum))
        }
    }
}
