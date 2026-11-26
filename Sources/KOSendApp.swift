import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct KOSendApp: App {
    @State private var player = DeckPlayer()
    @State private var library = TrackLibrary()

    var body: some Scene {
        WindowGroup {
            DeckScreen(player: player, library: library)
                .preferredColorScheme(.light)
        }
    }
}

enum Faceplate {
    static let headerGray = Color(red: 219 / 255, green: 221 / 255, blue: 219 / 255)
    static let metal = Color(red: 0.784, green: 0.804, blue: 0.816)
    static let rail = Color(red: 0.694, green: 0.729, blue: 0.749)
    static let plate = Color(red: 0.71, green: 0.75, blue: 0.776)
    static let ink = Color(red: 0.09, green: 0.10, blue: 0.106)
    static let caseLine = Color(red: 0.33, green: 0.38, blue: 0.41)
    static let screen = Color(red: 0.067, green: 0.09, blue: 0.102)
    static let screenInk = Color(red: 0.945, green: 0.961, blue: 0.949)
    static let screenMuted = Color(red: 0.74, green: 0.79, blue: 0.8)
    static let orange = Color(red: 241 / 255, green: 90 / 255, blue: 34 / 255)
    static let teal = Color(red: 0.22, green: 0.68, blue: 0.63)
    static let tealBright = Color(red: 0.475, green: 0.945, blue: 0.87)
    static let key = Color(red: 0.875, green: 0.89, blue: 0.895)

    static func label(_ size: CGFloat = 11, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func deckTitle(_ text: String) -> some View {
        Text(text)
            .font(label(13, weight: .bold))
            .textCase(.uppercase)
            .accessibilityAddTraits(.isHeader)
    }

    static func deckInsets(compact: Bool) -> (top: CGFloat, leading: CGFloat) {
        compact ? (7, 9) : (11, 12)
    }
}

private struct DeckScreen: View {
    @Bindable var player: DeckPlayer
    let library: TrackLibrary
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var browserDeck: UInt32?
    @State private var relinkingFolder: UUID?
    @State private var pickingFolder = false

    private var keepsScreenAwake: Bool {
        scenePhase == .active && player.decks.contains(where: \.isPlaying)
    }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let compact = landscape && geometry.size.height < 400
            // Use some of the bottom inset while leaving clearance above the Home indicator.
            let extraHeight = landscape ? min(8, geometry.safeAreaInsets.bottom / 2) : 0
            let panelHeight = geometry.size.height + extraHeight
            let artworkSize = landscape ? min(46, max(34, panelHeight - 339)) : 46
            ScrollView {
                VStack(spacing: 0) {
                    header

                    let layout = landscape ? AnyLayout(HStackLayout(alignment: .top, spacing: 0))
                        : AnyLayout(VStackLayout(spacing: 0))
                    layout {
                        ForEach(player.decks, id: \.index) { deck in
                            DeckView(deck: deck, player: player, compact: compact, fillsHeight: landscape, artworkSize: artworkSize) {
                                browserDeck = deck.index
                            }
                            .accessibilityHidden(browserDeck == deck.index)
                            .overlay {
                                if browserDeck == deck.index {
                                    TrackBrowser(
                                        library: library, deckNumber: deck.number, compact: compact, played: player.playedTracks,
                                        loading: deck.isImporting, close: { browserDeck = nil },
                                        addFolder: { pickFolder() }, relink: { pickFolder(replacing: $0) },
                                        select: { id in
                                            Task {
                                                if await player.loadTrack(id, from: library, on: deck),
                                                   browserDeck == deck.index {
                                                    browserDeck = nil
                                                }
                                            }
                                        }
                                    )
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if !landscape && deck.index == 0 {
                                    Rectangle()
                                        .fill(Faceplate.ink)
                                        .frame(height: 1)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                    }
                }
                .frame(
                    maxWidth: .infinity,
                    minHeight: landscape ? panelHeight : nil,
                    alignment: .top
                )
            }
            .scrollBounceBehavior(.basedOnSize)
            .ignoresSafeArea(.container, edges: landscape ? .bottom : [])
        }
        .background(Faceplate.metal.ignoresSafeArea())
        .foregroundStyle(Faceplate.ink)
        .onAppear { player.start() }
        .task { await library.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                player.start()
                Task { await library.refresh() }
            }
            if phase == .background { player.enterBackground() }
        }
        .onChange(of: keepsScreenAwake, initial: true) { _, keepAwake in
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            let replacement = relinkingFolder
            relinkingFolder = nil
            switch result {
            case .success(let url):
                Task { await library.addFolder(url, replacing: replacement) }
            case .failure(let error):
                player.issue = .init(title: "Couldn't open Files", detail: error.localizedDescription)
            }
        }
        .onChange(of: library.issue) { _, issue in
            guard let issue else { return }
            player.issue = .init(title: "Track Library", detail: issue)
            library.clearIssue()
        }
        .alert(item: $player.issue) { issue in
            Alert(title: Text(issue.title), message: Text(issue.detail), dismissButton: .default(Text("OK")))
        }
    }

    private func pickFolder(replacing id: UUID? = nil) {
        relinkingFolder = id
        pickingFolder = true
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .top, spacing: 0) {
                    Image("KOLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 49, height: 23)
                    Rectangle()
                        .frame(width: 18, height: 2)
                        .padding(.top, 8)
                    Text("SEND")
                        .font(.system(size: 16, weight: .light))
                        .padding(.leading, 7)
                }
                .foregroundStyle(.black)
                .padding(.top, 3)

                Text(verbatim: "ファイルプレーヤー")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Faceplate.orange)
            }
            .fixedSize()
            .padding(.leading, 10)
            .padding(.vertical, 10)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("K.O. Send, file player")
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            usbStatus
            Button {
                pickFolder()
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 30, height: 26)
                    .background(Faceplate.key)
                    .overlay { Rectangle().strokeBorder(Faceplate.ink) }
                    .frame(minWidth: 38, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Import track folder")
        }
        .padding(.trailing, 8)
        .background(Faceplate.headerGray, ignoresSafeAreaEdges: [.top, .horizontal])
        .overlay(alignment: .bottom) { rule }
    }

    private var usbStatus: some View {
        let fontSize: CGFloat = 10
        let status = player.route.label.uppercased()
        let statusWidth = (status as NSString).size(withAttributes: [
            .font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
        ]).width.rounded(.up)

        return HStack(spacing: 6) {
            Rectangle()
                .fill(player.route == .ready ? Color(red: 0, green: 0.45, blue: 0.42) : Faceplate.orange)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text("EP–136").fontWeight(.bold)
            Text(status)
                .fixedSize()
                .contentTransition(.opacity)
                .frame(width: statusWidth, alignment: .leading)
                .clipped()
        }
        .font(Faceplate.label(fontSize))
        .textCase(.uppercase)
        .lineLimit(1)
        .padding(.horizontal, 7)
        .frame(height: 26)
        .background(Faceplate.key)
        .overlay { Rectangle().strokeBorder(Faceplate.ink, lineWidth: 1) }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: player.route)
        .accessibilityElement(children: .combine)
    }

    private var rule: some View {
        Rectangle()
            .fill(Faceplate.ink)
            .frame(height: 1)
            .ignoresSafeArea(.container, edges: .horizontal)
    }
}

private struct DeckView: View {
    let deck: DeckPlayer.Deck
    let player: DeckPlayer
    let compact: Bool
    let fillsHeight: Bool
    let artworkSize: CGFloat
    let load: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isDraggingPlatter = false
    @State private var waveformScrub: WaveformScrub?
    @State private var liveSeek: LiveSeek?
    @State private var liveSeekTask: Task<Void, Never>?
    @State private var jogDrag: PlatterJog?
    @State private var jogRotation = 0.0
    @State private var jogZoomTask: Task<Void, Never>?
    @State private var cueHoldTask: Task<Void, Never>?
    @State private var cueLight = true

    private var spacing: CGFloat { compact ? 6 : 8 }
    private var elapsed: Double {
        if let jogDrag { return jogDrag.position }
        if let waveformScrub, liveSeek != nil { return waveformScrub.position }
        return deck.position
    }
    private var duration: Double { deck.track?.duration ?? 0 }
    private var secondsRemaining: Double { max(0, duration - elapsed).rounded(.up) }
    private var progress: Double { duration > 0 ? min(1, elapsed / duration) : 0 }
    private var waveformViewport: ClosedRange<Double> {
        guard duration > 0 else { return 0 ... 1 }
        let jogging = jogDrag != nil || jogZoomTask != nil
        let zoom = waveformScrub?.zoom ?? (jogging ? WaveformScrub.zoomLimit(for: duration) : 1)
        return WaveformScrub.viewport(around: elapsed, duration: duration, zoom: zoom)
    }
    private var cueProgress: Double? {
        guard duration > 0, let position = deck.cuePosition else { return nil }
        return position / duration
    }
    private var isMaster: Bool { player.masterDeckIndex == deck.index }
    private var resumesPlaybackAfterSeek: Bool {
        !deck.isCuePreviewing && (deck.isPlaying || deck.isPreparing)
    }

    private var transportLabel: String {
        if deck.isCuePreviewing { return "Play" }
        if deck.isPreparing || deck.isWaitingForBeat { return "Cancel" }
        return deck.isPlaying ? "Pause" : "Play"
    }

    private var transportState: String? {
        if deck.isWaitingForBeat { return "Waiting" }
        return deck.track == nil ? "Empty" : nil
    }

    var body: some View {
        let insets = Faceplate.deckInsets(compact: compact)
        VStack(spacing: spacing) {
            HStack {
                Faceplate.deckTitle("Deck \(deck.number)")
                Spacer(minLength: 4)
                Text("USB \(deck.usbPair)")
                    .font(Faceplate.label())
            }
            .padding(.bottom, 4)
            .overlay(alignment: .bottom) { Rectangle().fill(Faceplate.caseLine).frame(height: 1) }

            trackDisplay
            dialPlate

            HStack(spacing: 7) {
                playKey
                cueKey
            }
        }
        .padding(.horizontal, insets.leading)
        .padding(.top, insets.top)
        .overlay(alignment: .trailing) {
            if fillsHeight && deck.index == 0 {
                Rectangle()
                    .fill(Faceplate.ink)
                    .frame(width: 1)
                    .offset(x: 0.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.bottom, spacing + KeyStyle.shadowOffset)
        .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil)
        .onChange(of: deck.track) {
            cancelLiveSeek()
            cancelJogZoom()
            jogRotation = 0
        }
        .onChange(of: deck.isQuantized) { _, quantized in
            if quantized { cancelJogZoom() }
        }
        .onChange(of: player.route) {
            cancelLiveSeek()
            cancelJogZoom()
        }
        .onChange(of: deck.isCuePreviewing) { _, previewing in
            if !previewing { cancelCueHold() }
        }
        .onDisappear {
            cancelLiveSeek()
            cancelJogZoom()
            cancelCueHold()
            player.releaseCue(deck)
        }
    }

    private var playKey: some View {
        TransportKey(
            enabled: deck.track != nil && player.route.canPlay,
            name: "\(transportLabel) deck \(deck.number)",
            style: KeyStyle(primary: true, playing: deck.isPlaying && !deck.isCuePreviewing),
            press: pressPlay
        ) {
            Label(transportLabel, systemImage: deck.isCuePreviewing ? "play.fill"
                  : deck.isPreparing || deck.isWaitingForBeat ? "xmark"
                  : deck.isPlaying ? "pause.fill" : "play.fill")
        }
    }

    private func pressPlay() {
        cancelLiveSeek(keepingWaveform: true)
        player.toggle(deck)
    }

    private var cueKey: some View {
        TransportKey(
            enabled: deck.track != nil && player.route.canPlay,
            name: "Cue deck \(deck.number)",
            value: deck.cuePosition.map { timecode($0) },
            style: KeyStyle(playing: cueLight && (deck.isAtCue || deck.isCuePreviewing)),
            press: beginCueHold,
            release: {
                cancelCueHold()
                player.releaseCue(deck)
            }
        ) {
            Text("Cue")
        }
    }

    private func beginCueHold() {
        cancelLiveSeek(keepingWaveform: true)
        cancelCueHold()
        player.pressCue(deck)
        guard deck.isCuePreviewing else { return }
        cueHoldTask = Task {
            do {
                try await Task.sleep(for: .seconds(2))
                for interval in [235, 175, 120, 80, 52, 38] {
                    for _ in 0 ..< 2 {
                        guard !Task.isCancelled, deck.isCuePreviewing else { return }
                        if !reduceMotion { cueLight.toggle() }
                        try await Task.sleep(for: .milliseconds(interval))
                    }
                }
                guard !Task.isCancelled, deck.isCuePreviewing else { return }
                player.toggle(deck)
                cancelCueHold()
            } catch {
                // Releasing Cue cancels the pending latch.
            }
        }
    }

    private func cancelCueHold() {
        cueHoldTask?.cancel()
        cueHoldTask = nil
        cueLight = true
    }

    private var trackInfo: some View {
        HStack(spacing: 7) {
            if let artwork = deck.metadata?.artwork {
                Image(decorative: artwork, scale: 3)
                    .resizable()
                    .scaledToFill()
                    .frame(width: artworkSize, height: artworkSize)
                    .clipped()
                    .accessibilityHidden(true)
            } else {
                DownloadArtwork(size: artworkSize)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(deck.isImporting ? "Loading…" : (deck.metadata?.title ?? deck.track?.name ?? "Load track"))
                    .font(Faceplate.label(14))
                    .lineLimit(1)
                if let artist = deck.metadata?.artist {
                    Text(artist)
                        .font(Faceplate.label(11))
                        .foregroundStyle(Faceplate.screenMuted)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            Text(deck.track == nil ? "–:––" : timecode(duration))
                .font(Faceplate.label())
                .foregroundStyle(Faceplate.screenMuted)
                .fixedSize()
                .accessibilityLabel(deck.track == nil ? "" : "Duration \(timecode(duration))")
        }
        .frame(height: artworkSize)
    }

    private var trackDisplay: some View {
        VStack(spacing: 0) {
            Button(action: load) {
                trackInfo
                    .padding(.horizontal, 7)
                    .padding(.top, 6)
                    .padding(.bottom, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(deck.isImporting)
            .accessibilityLabel("Load track on deck \(deck.number)")
            .accessibilityValue([
                deck.metadata?.title ?? deck.track?.name,
                deck.metadata?.artist,
                deck.track.map { "Duration \(timecode($0.duration))" }
            ].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Choose a track from the library.")

            GeometryReader { geometry in
                Waveform(
                    peaks: deck.waveform, progress: progress, cueProgress: cueProgress,
                    duration: duration, beatGrid: deck.beatGrid,
                    viewport: waveformViewport
                )
                    .overlay {
                        if deck.track != nil {
                            let width = geometry.size.width
                            WaveformTouchArea(
                                label: "Seek deck \(deck.number)",
                                value: "\(timecode(elapsed)) of \(timecode(duration))",
                                begin: { beginWaveformScrub(at: $0, width: width) },
                                move: { moveWaveformScrub(to: $0, width: width) },
                                end: { finishWaveformScrub(at: $0, width: width) },
                                adjust: { player.seek(deck, to: elapsed + $0) }
                            )
                        }
                    }
            }
            .frame(height: 44)
            .padding(.horizontal, 7)
        }
        .padding(.bottom, 3)
        .background(Faceplate.screen)
        .overlay { Rectangle().strokeBorder(Faceplate.ink, lineWidth: 1).allowsHitTesting(false) }
        .foregroundStyle(Faceplate.screenInk)
    }

    private var dialPlate: some View {
        ZStack {
            Canvas { context, size in
                var grid = Path()
                for x in stride(from: 0.0, to: size.width, by: 14) {
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                }
                for y in stride(from: 0.0, to: size.height, by: 14) {
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(0.27)), lineWidth: 1)
            }
            .accessibilityHidden(true)

            GeometryReader { geometry in
                let diameter = min(geometry.size.width - 12, geometry.size.height - 12)
                dial(diameter: max(0, diameter))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minHeight: compact ? 112 : 160, maxHeight: fillsHeight ? .infinity : 160)
        .background(Faceplate.plate)
        .overlay { Rectangle().strokeBorder(Faceplate.caseLine.opacity(0.55), lineWidth: 1).allowsHitTesting(false) }
        .overlay {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    dialControls
                    Spacer(minLength: 0)
                    TempoFader(deck: deck) { player.setManualTempo(deck, ratio: $0) }
                }
                .frame(height: min(132, geometry.size.height))
            }
        }
    }

    private var dialControls: some View {
        VStack(spacing: 0) {
            Toggle("Deck mode", isOn: Bindable(deck).isQuantized)
                .toggleStyle(DeckModeToggleStyle())
                .disabled(deck.beatGrid == nil)
                .accessibilityLabel("Deck \(deck.number) mode")
                .accessibilityValue(deck.isQuantized ? "Quantize" : "Jog")
                .accessibilityHint(deck.isQuantized
                    ? "Pausing and seeking snap to a beat. Switch to jog to move the platter by hand."
                    : "Drag around the platter to move forward or backward.")

            Button("Master") { player.makeMaster(deck) }
                .buttonStyle(DialKeyStyle(active: isMaster))
                .disabled(deck.bpm == nil)
                .accessibilityLabel("Tempo master, deck \(deck.number)")
                .accessibilityAddTraits(isMaster ? .isSelected : [])

            Button("Sync") { player.toggleSync(deck) }
                .buttonStyle(DialKeyStyle(active: deck.isTempoSynced))
                .disabled(!player.canSync(deck))
                .accessibilityLabel("Sync deck \(deck.number)")
                .accessibilityHint(deck.isTempoSynced
                    ? "Returns to the original tempo."
                    : "Matches the master deck's tempo and aligns beats when both beat grids are available.")
                .accessibilityAddTraits(deck.isTempoSynced ? .isSelected : [])
        }
        .frame(width: 65)
    }

    private func bpmReadout(_ text: String, name: String, description: String, color: Color, size: CGFloat = 11) -> some View {
        Text(text)
            .foregroundStyle(color)
            .font(Faceplate.label(size, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .highPriorityGesture(
                LongPressGesture().exclusively(before: TapGesture(count: 2))
                    .onEnded { _ in player.setManualTempo(deck, ratio: 1) }
            )
            .accessibilityLabel("\(name), deck \(deck.number)")
            .accessibilityValue(description)
            .accessibilityAction(named: Text("Reset tempo")) { player.setManualTempo(deck, ratio: 1) }
    }

    private func dial(diameter: CGFloat) -> some View {
        let remaining = timecode(secondsRemaining)
        let countdown = secondsRemaining > 0 ? "−\(remaining)" : remaining
        let captionOffset: CGFloat = compact ? 21 : 23
        let adjusted = deck.tempoRatio != 1
        let precision = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0 ... 1))
        let original = deck.originalBPM?.formatted(precision)
        let current = deck.effectiveBPM?.formatted(precision)
        let originalLabel = original.map { "\($0) BPM" } ?? "— BPM"
        let originalDescription = original.map { "\($0) BPM, original tempo" } ?? "Tempo unavailable"
        let change = tempoChangeLabel(deck.tempoRatio)
        let adjustedLabel = current ?? change
        let adjustedDescription = current.flatMap { current in original.map { "\(current) BPM, originally \($0) BPM" } }
            ?? "\(change) from original tempo"
        return ZStack {
            Circle().fill(Faceplate.key).strokeBorder(Faceplate.caseLine)
            PlatterRing(
                elapsed: elapsed,
                duration: duration,
                beatGrid: deck.isQuantized && jogDrag == nil ? deck.beatGrid : nil,
                tickRotation: deck.isQuantized && jogDrag == nil ? 0 : jogRotation + (jogDrag?.rotation ?? 0),
                isSpinning: deck.isPlaying && liveSeek == nil
            )
            Circle().fill(Faceplate.screen).padding(13)
            Circle().strokeBorder(Faceplate.caseLine, lineWidth: 3).padding(12)

            if deck.track != nil && (!deck.isQuantized || jogDrag != nil) {
                Color.clear.contentShape(Circle())
                    .gesture(platterGesture(diameter: diameter))
                    .accessibilityElement()
                    .accessibilityLabel("Jog platter, deck \(deck.number)")
                    .accessibilityValue("Time remaining \(remaining)")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: player.jog(deck, by: 0.25)
                        case .decrement: player.jog(deck, by: -0.25)
                        @unknown default: break
                        }
                    }
            }

            ZStack {
                Text(deck.track == nil ? "–:––" : countdown)
                    .font(Faceplate.label(compact ? 21 : 24, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .accessibilityLabel(deck.track == nil ? "No track loaded" : "Time remaining \(remaining)")
                    .allowsHitTesting(false)
                if deck.track != nil {
                    bpmReadout(
                        originalLabel,
                        name: adjusted ? "Original BPM" : "BPM",
                        description: originalDescription,
                        color: adjusted ? Faceplate.screenMuted : Faceplate.screenInk,
                        size: 10
                    )
                    .offset(y: 2 - captionOffset)
                }
                if adjusted {
                    bpmReadout(adjustedLabel, name: "BPM", description: adjustedDescription, color: Faceplate.orange)
                        .offset(y: captionOffset)
                } else if let transportState {
                    Text(transportState)
                        .font(Faceplate.label(9))
                        .textCase(.uppercase)
                        .foregroundStyle(Faceplate.screenMuted)
                        .offset(y: captionOffset)
                        .allowsHitTesting(false)
                }
            }
            .foregroundStyle(Faceplate.screenInk)
            .padding(.horizontal, 19)
        }
        .frame(width: diameter, height: diameter)
        .onChange(of: isDraggingPlatter) { _, dragging in
            if !dragging { finishPlatterJog() }
        }
    }

    private func platterGesture(diameter: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($isDraggingPlatter) { _, dragging, _ in dragging = true }
            .onChanged { value in
                guard waveformScrub == nil, duration > 0 else { return }
                if jogDrag == nil {
                    cancelJogZoom()
                    liveSeek = LiveSeek(resumesPlayback: resumesPlaybackAfterSeek)
                }
                var drag = jogDrag ?? PlatterJog(
                    start: value.startLocation, diameter: diameter, position: deck.position
                )
                let previousPosition = drag.position
                drag.move(to: value.location, diameter: diameter, duration: duration)
                jogDrag = drag
                if drag.position != previousPosition { updateLiveSeek() }
            }
            .onEnded { value in
                guard var drag = jogDrag else { return }
                drag.move(to: value.location, diameter: diameter, duration: duration)
                jogDrag = drag
                finishPlatterJog()
            }
    }

    private func finishPlatterJog() {
        guard let drag = jogDrag else { return }
        jogRotation = (jogRotation + drag.rotation).truncatingRemainder(dividingBy: 360)
        if liveSeek?.lastPosition == nil, drag.rotation == 0 {
            cancelLiveSeek()
            return
        }
        finishLiveSeek(at: drag.position)
        guard !deck.isQuantized else { return }
        jogZoomTask = Task {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch { return }
            guard !Task.isCancelled else { return }
            jogZoomTask = nil
        }
    }

    private func cancelJogZoom() {
        jogZoomTask?.cancel()
        jogZoomTask = nil
    }

    private func beginWaveformScrub(at point: CGPoint, width: CGFloat) {
        guard jogDrag == nil, width > 0, duration > 0 else { return }
        cancelJogZoom()
        liveSeek = LiveSeek(resumesPlayback: resumesPlaybackAfterSeek)
        waveformScrub = WaveformScrub(start: point, width: width, duration: duration)
        updateLiveSeek()
    }

    private func moveWaveformScrub(to point: CGPoint, width: CGFloat) {
        guard width > 0, duration > 0, var scrub = waveformScrub else { return }
        let position = liveSeek == nil ? deck.position : scrub.position
        scrub.move(to: point, from: position, width: width, duration: duration)
        waveformScrub = scrub
        if liveSeek == nil {
            guard scrub.position != position else { return }
            liveSeek = LiveSeek(resumesPlayback: resumesPlaybackAfterSeek)
        }
        updateLiveSeek()
    }

    private func finishWaveformScrub(at point: CGPoint?, width: CGFloat) {
        guard width > 0, duration > 0, var scrub = waveformScrub else { return }
        if let point { scrub.move(to: point, from: scrub.position, width: width, duration: duration) }
        finishLiveSeek(at: deck.seekPosition(to: scrub.position, duration: duration))
    }

    private func finishLiveSeek(at position: Double) {
        let seek = liveSeek
        cancelLiveSeek()
        guard let seek else { return }
        if seek.resumesPlayback, seek.lastPosition == position, (deck.isPlaying || deck.isPreparing),
           abs(deck.position - position) < 0.12 {
            return
        }
        player.scrub(deck, to: position, resumesPlayback: seek.resumesPlayback, finished: true)
    }

    private func updateLiveSeek() {
        guard var seek = liveSeek, let position = jogDrag?.position ?? waveformScrub?.position,
              position != seek.lastPosition else { return }
        let now = ContinuousClock.now
        if let lastSeek = seek.lastTime, seek.resumesPlayback,
           now < lastSeek + .milliseconds(50) {
            // Keep only the latest audio target while drawing every finger update.
            guard liveSeekTask == nil else { return }
            liveSeekTask = Task {
                do {
                    try await Task.sleep(until: lastSeek + .milliseconds(50), clock: .continuous)
                } catch { return }
                guard !Task.isCancelled else { return }
                liveSeekTask = nil
                updateLiveSeek()
            }
            return
        }
        liveSeekTask?.cancel()
        liveSeekTask = nil
        seek.lastTime = now
        seek.lastPosition = position
        liveSeek = seek
        player.scrub(deck, to: position, resumesPlayback: seek.resumesPlayback)
    }

    private func cancelLiveSeek(keepingWaveform: Bool = false) {
        liveSeekTask?.cancel()
        liveSeekTask = nil
        liveSeek = nil
        if !keepingWaveform { waveformScrub = nil }
        jogDrag = nil
    }
}

private struct LiveSeek {
    let resumesPlayback: Bool
    var lastPosition: Double?
    var lastTime: ContinuousClock.Instant?
}

private struct WaveformScrub {
    private let startY: CGFloat
    private var lastX: CGFloat
    private(set) var zoom = 1.0
    private(set) var position: Double

    init(start: CGPoint, width: CGFloat, duration: Double) {
        startY = start.y
        lastX = min(width, max(0, start.x))
        position = lastX / width * duration
    }

    mutating func move(to point: CGPoint, from startPosition: Double, width: CGFloat, duration: Double) {
        // Ignore small vertical drift. Moving farther down gives progressively finer control.
        let precision = min(1, max(0, (point.y - startY - 12) / 68))
        zoom = pow(Self.zoomLimit(for: duration), precision)
        let x = min(width, max(0, point.x))
        position = min(duration, max(0, startPosition + (x - lastX) / width * duration / zoom))
        lastX = x
    }

    static func zoomLimit(for duration: Double) -> Double {
        min(24, max(1, duration / 2))
    }

    static func viewport(around position: Double, duration: Double, zoom: Double) -> ClosedRange<Double> {
        let span = 1 / zoom
        let start = min(1 - span, max(0, position / duration - span / 2))
        return start ... min(1, start + span)
    }
}

private struct PlatterJog {
    // One revolution of a 33⅓ RPM platter takes 1.8 seconds.
    static let secondsPerTurn = 1.8

    private var previousAngle: Double?
    private(set) var rotation = 0.0
    private(set) var position: Double

    init(start: CGPoint, diameter: CGFloat, position: Double) {
        self.position = position
        previousAngle = angle(at: start, diameter: diameter)
    }

    mutating func move(to point: CGPoint, diameter: CGFloat, duration: Double) {
        let angle = angle(at: point, diameter: diameter)
        defer { previousAngle = angle }
        guard let angle, let previousAngle else { return }
        let delta = (angle - previousAngle).remainder(dividingBy: 2 * .pi)
        rotation += delta * 180 / .pi
        position = min(duration, max(0, position + delta / (2 * .pi) * Self.secondsPerTurn))
    }

    private func angle(at point: CGPoint, diameter: CGFloat) -> Double? {
        let x = point.x - diameter / 2
        let y = point.y - diameter / 2
        guard hypot(x, y) >= diameter * 0.12 else { return nil }
        return atan2(x, -y)
    }
}

private struct PlatterRing: View {
    let elapsed: Double
    let duration: Double
    let beatGrid: BeatGrid?
    let tickRotation: Double
    let isSpinning: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotation: Double = 0

    private var targetRotation: Double {
        guard duration > 0 else { return 0 }
        if reduceMotion { return 360 * elapsed / duration }
        guard let beatGrid else { return 360 * elapsed / PlatterJog.secondsPerTurn }
        return 90 * (elapsed - beatGrid.barStart) / beatGrid.interval
    }

    var body: some View {
        PlatterRingFace(
            rotation: rotation,
            tickRotation: tickRotation,
            showsDot: duration > 0,
            flashesOnBeats: beatGrid != nil && isSpinning && !reduceMotion
        )
            .onChange(of: targetRotation, initial: true) { previous, current in
                let advance = current - previous
                let animate = isSpinning && !reduceMotion && advance > 0 && advance < 50
                withAnimation(animate ? .linear(duration: 0.1) : nil) {
                    rotation = current
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct PlatterRingFace: View, Animatable {
    var rotation: Double
    let tickRotation: Double
    let showsDot: Bool
    let flashesOnBeats: Bool

    var animatableData: Double {
        get { rotation }
        set { rotation = newValue }
    }

    private var beatFlash: (tick: Int, strength: Double)? {
        guard showsDot, flashesOnBeats, rotation >= 0 else { return nil }
        let angleInBar = rotation.truncatingRemainder(dividingBy: 360)
        let beat = angleInBar / 90
        let quarter = Int(beat)
        let beatProgress = beat - Double(quarter)
        guard beatProgress < 0.72 else { return nil }
        let remaining = 1 - min(1, max(0, beatProgress - 0.12) / 0.60)
        let strength = remaining * remaining * (3 - 2 * remaining)
        return (quarter * 9, strength)
    }

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = max(1, center.x - 5)
            let pulse = beatFlash
            let strength = pulse?.strength ?? 0
            var ticks = Path()
            var flash = Path()
            for tick in 0 ..< 36 {
                let angle = (Double(tick) * 10 + tickRotation) * .pi / 180
                let dx = sin(angle)
                let dy = cos(angle)
                let inner = outer - (tick.isMultiple(of: 9) ? 6 : 3)
                let start = CGPoint(x: center.x + outer * dx, y: center.y - outer * dy)
                let end = CGPoint(x: center.x + inner * dx, y: center.y - inner * dy)
                ticks.move(to: start)
                ticks.addLine(to: end)
                if tick == pulse?.tick {
                    flash.move(to: CGPoint(x: start.x + 3 * strength * dx, y: start.y - 3 * strength * dy))
                    flash.addLine(to: CGPoint(x: end.x - 0.75 * strength * dx, y: end.y + 0.75 * strength * dy))
                }
            }
            context.stroke(ticks, with: .color(Faceplate.caseLine), lineWidth: 1)
            context.stroke(flash, with: .color(Faceplate.orange.opacity(strength)), lineWidth: 1 + 2.25 * strength)

            if showsDot {
                // The dot waits at the top until the first detected beat.
                let angle = max(0, rotation) * .pi / 180
                let radius = center.x - 6.5
                let dotSize: CGFloat = 9
                let dot = CGRect(
                    x: center.x + radius * sin(angle) - dotSize / 2,
                    y: center.y - radius * cos(angle) - dotSize / 2,
                    width: dotSize,
                    height: dotSize
                )
                context.fill(Path(ellipseIn: dot), with: .color(Faceplate.orange))
            }
        }
    }
}

private struct DownloadArtwork: View {
    let size: CGFloat

    var body: some View {
        Rectangle()
            .strokeBorder(Faceplate.screenMuted.opacity(0.5), lineWidth: 1)
            .frame(width: size, height: size)
            .overlay {
                Canvas { context, _ in
                    var icon = Path()
                    icon.move(to: CGPoint(x: 7, y: 1))
                    icon.addLine(to: CGPoint(x: 7, y: 10))
                    icon.move(to: CGPoint(x: 3, y: 6))
                    icon.addLine(to: CGPoint(x: 7, y: 10))
                    icon.addLine(to: CGPoint(x: 11, y: 6))
                    icon.move(to: CGPoint(x: 1, y: 9))
                    icon.addLine(to: CGPoint(x: 1, y: 13))
                    icon.addLine(to: CGPoint(x: 13, y: 13))
                    icon.addLine(to: CGPoint(x: 13, y: 9))
                    context.stroke(icon, with: .color(Faceplate.screenMuted), lineWidth: 1.25)
                }
                .frame(width: 14, height: 14)
            }
    }
}

private struct Waveform: View {
    let peaks: [Float]
    let progress: Double
    let cueProgress: Double?
    let duration: Double
    let beatGrid: BeatGrid?
    let viewport: ClosedRange<Double>

    var body: some View {
        Canvas { context, size in
            let ruler = beatRuler(in: size)
            let waveformHeight = size.height - (ruler == nil ? 0 : 10)
            let mid = waveformHeight / 2
            var grid = Path()
            for x in stride(from: 0.5, to: size.width, by: 12) {
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: waveformHeight))
            }
            for y in stride(from: mid.truncatingRemainder(dividingBy: 7), to: waveformHeight, by: 7) {
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(Faceplate.screenMuted.opacity(0.2)), lineWidth: 0.5)

            let start = viewport.lowerBound
            let span = viewport.upperBound - start
            // Use the middle of each overview bar so isolated transients don't fill the whole display.
            let detail = min(1, (1 - span) * 2)
            let peakCount = Double(peaks.count)
            let overviewHeight = mid - 2
            let detailHeight = mid * 0.60
            let barCount = min(144, max(1, Int(size.width / 2.3)))
            let step = size.width / CGFloat(barCount)
            for index in 0 ..< (peaks.isEmpty ? 0 : barCount) {
                let from = start + Double(index) / Double(barCount) * span
                let to = start + Double(index + 1) / Double(barCount) * span
                let center = min(peaks.count - 1, Int((from + to) / 2 * peakCount))
                let overviewAmplitude = CGFloat(peaks[center]) * overviewHeight
                var amplitude = overviewAmplitude
                if detail > 0 {
                    let lower = min(peaks.count - 1, Int(from * peakCount))
                    let upper = min(peaks.count, max(lower + 1, Int((to * peakCount).rounded(.up))))
                    let energy = peaks[lower ..< upper].reduce(Float.zero) { $0 + $1 * $1 } / Float(upper - lower)
                    let detailAmplitude = CGFloat(energy.squareRoot()) * detailHeight
                    amplitude += detail * (detailAmplitude - overviewAmplitude)
                }
                let x = CGFloat(index) * step
                amplitude = max(1, amplitude)
                let bar = CGRect(x: x, y: mid - amplitude, width: max(0.5, step - 0.75), height: amplitude * 2)
                context.fill(Path(bar), with: .color(from < progress ? Faceplate.tealBright : Faceplate.teal))
            }
            if let ruler {
                var divider = Path()
                divider.move(to: CGPoint(x: 0, y: waveformHeight))
                divider.addLine(to: CGPoint(x: size.width, y: waveformHeight))
                context.stroke(divider, with: .color(Faceplate.screenMuted.opacity(0.35)), lineWidth: 0.5)
                context.stroke(ruler.beats, with: .color(Faceplate.screenMuted.opacity(0.68)), lineWidth: 1)
                context.stroke(ruler.bars, with: .color(Faceplate.screenInk), lineWidth: 1.5)
            }
            if duration > 0 && viewport.contains(progress) {
                let playedTo = (progress - start) / span * max(0, size.width - 1)
                context.fill(Path(CGRect(x: playedTo, y: 0, width: 1, height: size.height)), with: .color(Faceplate.orange))
            }
            if let cueProgress, viewport.contains(cueProgress) {
                let x = (cueProgress - start) / span * max(0, size.width - 1)
                var flag = Path()
                flag.move(to: CGPoint(x: max(0, x - 3), y: 0))
                flag.addLine(to: CGPoint(x: min(size.width, x + 3), y: 0))
                flag.addLine(to: CGPoint(x: x, y: 6))
                flag.closeSubpath()
                context.fill(flag, with: .color(Faceplate.screenInk))
            }
        }
        .accessibilityHidden(true)
    }

    private func beatRuler(in size: CGSize) -> (beats: Path, bars: Path)? {
        guard let beatGrid, beatGrid.interval > 0, duration > 0,
              viewport != 0 ... 1 else { return nil }
        let start = viewport.lowerBound * duration
        let visibleSeconds = (viewport.upperBound - viewport.lowerBound) * duration
        guard visibleSeconds > 0 else { return nil }
        let width = max(0, size.width - 1)
        let beatSpacing = width * beatGrid.interval / visibleSeconds
        let beatsPerBar = 4
        guard beatSpacing * Double(beatsPerBar) >= 5 else { return nil }

        let barBeat = Int(((beatGrid.barStart - beatGrid.origin) / beatGrid.interval).rounded())
        let firstBeat = max(0, Int(ceil((start - beatGrid.origin) / beatGrid.interval)))
        let lastBeat = Int(floor((start + visibleSeconds - beatGrid.origin) / beatGrid.interval))
        let step = beatSpacing >= 5 ? 1 : beatsPerBar
        let offset = ((barBeat - firstBeat) % step + step) % step
        var beats = Path()
        var bars = Path()
        let bottom = size.height - 1
        for index in stride(from: firstBeat + offset, through: lastBeat, by: step) {
            let beatTime = beatGrid.origin + Double(index) * beatGrid.interval
            let x = (beatTime - start) / visibleSeconds * width
            if (index - barBeat).isMultiple(of: beatsPerBar) {
                bars.move(to: CGPoint(x: x, y: bottom - 7))
                bars.addLine(to: CGPoint(x: x, y: bottom))
            } else {
                beats.move(to: CGPoint(x: x, y: bottom - 3))
                beats.addLine(to: CGPoint(x: x, y: bottom))
            }
        }
        return (beats, bars)
    }
}

private struct TempoFader: View {
    let deck: DeckPlayer.Deck
    let adjust: (Double) -> Void

    private var range: ClosedRange<Double> { DeckPlayer.manualTempoRange }
    private var enabled: Bool { deck.track != nil }

    var body: some View {
        GeometryReader { geometry in
            let railWidth: CGFloat = 26
            let center = geometry.size.width - 6 - railWidth / 2
            let top: CGFloat = 15
            let travel = max(1, geometry.size.height - 2 * top)
            let ratio = min(max(deck.tempoRatio, range.lowerBound), range.upperBound)
            let fraction = (ratio - range.lowerBound) / (range.upperBound - range.lowerBound)

            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Faceplate.rail)
                    .strokeBorder(Faceplate.caseLine, lineWidth: 1)
                    .frame(width: railWidth, height: travel + 18)
                    .position(x: center, y: top + travel / 2)
                Rectangle()
                    .fill(Faceplate.screen)
                    .frame(width: 3, height: travel)
                    .position(x: center, y: top + travel / 2)

                RoundedRectangle(cornerRadius: 2)
                    .fill(deck.tempoRatio == 1 ? Faceplate.key : Faceplate.orange)
                    .strokeBorder(Faceplate.ink, lineWidth: 1)
                    .background {
                        RoundedRectangle(cornerRadius: 2).fill(Faceplate.caseLine).offset(x: 1, y: 2)
                    }
                    .overlay {
                        Rectangle().fill(Faceplate.ink).frame(width: 12, height: 1)
                    }
                    .frame(width: 21, height: 13)
                    .position(x: center, y: top + travel * fraction)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let y = drag.location.y
                if abs(y - (top + travel / 2)) <= 2 {
                    adjust(1)
                } else {
                    let position = min(1, max(0, (y - top) / travel))
                    adjust(range.lowerBound + position * (range.upperBound - range.lowerBound))
                }
            })
            .allowsHitTesting(enabled)
        }
        .frame(width: 65)
        .accessibilityElement()
        .accessibilityLabel("Tempo fader, deck \(deck.number)")
        .accessibilityValue(deck.tempoRatio == 1 ? "Original tempo" : tempoChangeLabel(deck.tempoRatio))
        .accessibilityAdjustableAction { direction in
            let ratio = min(max(deck.tempoRatio, range.lowerBound), range.upperBound)
            switch direction {
            case .increment: adjust(ratio + 0.005)
            case .decrement: adjust(ratio - 0.005)
            @unknown default: break
            }
        }
        .accessibilityHidden(!enabled)
    }
}

private struct DeckModeToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Faceplate.key)
                    .strokeBorder(Faceplate.ink, lineWidth: 1)
                    .frame(width: 52, height: 22)
                    .offset(y: 2)

                RoundedRectangle(cornerRadius: 3)
                    .fill(Faceplate.orange.opacity(0.6))
                    .strokeBorder(Faceplate.ink, lineWidth: 1.25)
                    .frame(width: 26, height: 24)
                    .offset(x: (configuration.isOn ? -13 : 13) + 2, y: 2)

                RoundedRectangle(cornerRadius: 3)
                    .fill(Faceplate.orange)
                    .strokeBorder(Faceplate.ink, lineWidth: 1.25)
                    .frame(width: 26, height: 23)
                    .offset(x: configuration.isOn ? -13 : 13, y: -2)

                HStack(spacing: 0) {
                    Text("Q").frame(width: 26).opacity(isEnabled ? 1 : 0.45)
                    Text("J").frame(width: 26)
                }
                .font(Faceplate.label(12, weight: .bold))
                .foregroundStyle(Faceplate.ink)
            }
            .frame(width: 65, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .animation(.easeInOut(duration: 0.15), value: configuration.isOn)
    }
}

private struct DialKeyStyle: ButtonStyle {
    let active: Bool
    var faceWidth: CGFloat = 50
    var fontSize: CGFloat = 10
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Faceplate.label(fontSize, weight: .bold))
            .textCase(.uppercase)
            .foregroundStyle(Faceplate.ink.opacity(enabled ? 1 : 0.5))
            .frame(width: faceWidth, height: 23)
            .background(active ? Faceplate.orange : Faceplate.key)
            .overlay { Rectangle().strokeBorder(Faceplate.caseLine, lineWidth: 1) }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .padding(.trailing, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
    }
}

private struct TransportKey<Label: View>: View {
    let enabled: Bool
    let name: String
    var value: String? = nil
    let style: KeyStyle
    let press: () -> Void
    var release: () -> Void = {}
    @ViewBuilder let label: () -> Label
    @State private var held = false

    var body: some View {
        style.face(label(), pressed: held, enabled: enabled)
            .accessibilityHidden(true)
            .overlay {
                TransportTouchArea(
                    enabled: enabled, label: name, value: value,
                    press: {
                        held = true
                        press()
                    },
                    release: {
                        held = false
                        release()
                    }
                )
            }
    }
}

private struct WaveformTouchArea: UIViewRepresentable {
    let label: String
    let value: String
    let begin: (CGPoint) -> Void
    let move: (CGPoint) -> Void
    let end: (CGPoint?) -> Void
    let adjust: (Double) -> Void

    func makeUIView(context: Context) -> WaveformControl {
        let control = WaveformControl()
        control.isExclusiveTouch = false
        control.isAccessibilityElement = true
        control.accessibilityTraits = .adjustable
        return control
    }

    func updateUIView(_ control: WaveformControl, context: Context) {
        control.accessibilityLabel = label
        control.accessibilityValue = value
        control.begin = begin
        control.move = move
        control.end = end
        control.adjust = adjust
    }

    final class WaveformControl: UIControl {
        var begin: ((CGPoint) -> Void)?
        var move: ((CGPoint) -> Void)?
        var end: ((CGPoint?) -> Void)?
        var adjust: ((Double) -> Void)?

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            begin?(touch.location(in: self))
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            move?(touch.location(in: self))
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            end?(touch?.location(in: self))
            super.endTracking(touch, with: event)
        }

        override func cancelTracking(with event: UIEvent?) {
            end?(nil)
            super.cancelTracking(with: event)
        }

        override func accessibilityIncrement() { adjust?(5) }
        override func accessibilityDecrement() { adjust?(-5) }
    }
}

private struct TransportTouchArea: UIViewRepresentable {
    let enabled: Bool
    let label: String
    let value: String?
    let press: () -> Void
    let release: () -> Void

    func makeUIView(context: Context) -> TransportControl {
        let control = TransportControl()
        control.isExclusiveTouch = false
        control.isAccessibilityElement = true
        return control
    }

    func updateUIView(_ control: TransportControl, context: Context) {
        control.isEnabled = enabled
        control.accessibilityLabel = label
        control.accessibilityValue = value
        control.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
        control.press = press
        control.release = release
    }

    final class TransportControl: UIControl {
        var press: (() -> Void)?
        var release: (() -> Void)?
        private var held = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var parent = superview
            while let view = parent {
                if let scrollView = view as? UIScrollView {
                    scrollView.delaysContentTouches = false
                    return
                }
                parent = view.superview
            }
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard isEnabled else { return false }
            held = true
            press?()
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            finishPress()
            super.endTracking(touch, with: event)
        }

        override func cancelTracking(with event: UIEvent?) {
            finishPress()
            super.cancelTracking(with: event)
        }

        override func accessibilityActivate() -> Bool {
            guard isEnabled else { return false }
            press?()
            release?()
            return true
        }

        private func finishPress() {
            guard held else { return }
            held = false
            release?()
        }
    }
}

private struct KeyStyle {
    static let shadowOffset: CGFloat = 2

    var primary = false
    var playing = false

    func face(_ label: some View, pressed: Bool, enabled: Bool) -> some View {
        label
            .labelStyle(.titleAndIcon)
            .font(Faceplate.label(11, weight: .bold))
            .textCase(.uppercase)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(Faceplate.ink.opacity(enabled ? 1 : 0.55))
            .background(playing ? Faceplate.orange : primary ? Faceplate.rail : Faceplate.key)
            .overlay { Rectangle().strokeBorder(Faceplate.ink, lineWidth: 1).allowsHitTesting(false) }
            .offset(x: pressed ? Self.shadowOffset : 0, y: pressed ? Self.shadowOffset : 0)
            .background { Faceplate.caseLine.offset(x: Self.shadowOffset, y: Self.shadowOffset) }
            .contentShape(Rectangle())
    }
}

private func timecode(_ seconds: Double) -> String {
    let whole = Int(max(0, seconds))
    return String(format: "%02d:%02d", whole / 60, whole % 60)
}

private func tempoChangeLabel(_ ratio: Double) -> String {
    String(format: "%+.1f%%", (ratio - 1) * 100)
}
