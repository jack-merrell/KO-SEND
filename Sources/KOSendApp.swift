import AVFAudio
import Combine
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

    static let trackInfoTopInset: CGFloat = 6
    static let trackInfoBottomInset: CGFloat = 2
}

private struct DeckScreen: View {
    private enum Page { case settings, library, memos }
    private enum FolderRequest { case library(replacing: UUID?), recording }

    @Bindable var player: DeckPlayer
    let library: TrackLibrary
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var interfaceOrientation: UIInterfaceOrientation = .unknown
    @State private var page: Page?
    @State private var memos = MemoRecorder()
    @State private var samplerReturnsToLibrary = false
    @State private var samplerLibrarySample: URL?
    @State private var settingsShowsSampler = false
    @State private var confirmMemoExit = false
    @State private var browserDeck: UInt32?
    @State private var folderRequest: FolderRequest = .library(replacing: nil)
    @State private var pickingFolder = false

    private var keepsScreenAwake: Bool {
        scenePhase == .active &&
            (player.preventSleepEnabled || player.decks.contains { $0.isPlaying || $0.isAdvancing })
    }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let compact = landscape && geometry.size.height < 400
            let safeInsets = geometry.safeAreaInsets
            let balancedSideInset = max(safeInsets.leading, safeInsets.trailing)
            let panelHeight = geometry.size.height + (landscape && !player.samplePads.visible ? safeInsets.bottom : 0)
            let artworkSize = landscape ? min(52, max(40, panelHeight - 333)) : 52
            let deckInsets = Faceplate.deckInsets(compact: compact)
            let outerInset = landscape ? deckInsets.leading - 6 : deckInsets.leading
            let sidebar = landscape && player.navigationStyle == .sidebar
                ? PlayerSidebar.Side(interfaceOrientation: interfaceOrientation) : nil
            let margins = EdgeInsets(
                top: 0,
                leading: outerInset + (landscape ? balancedSideInset - safeInsets.leading : 0),
                bottom: 0,
                trailing: outerInset + (landscape ? balancedSideInset - safeInsets.trailing : 0)
            )
            let sidebarInset = max(0, PlayerSidebar.width - balancedSideInset)
            let deckMargins = EdgeInsets(
                top: 0, leading: margins.leading + (sidebar == nil ? 0 : sidebarInset),
                bottom: 0, trailing: margins.trailing + (sidebar == nil ? 0 : sidebarInset)
            )

            ZStack {
                decks(landscape: landscape, compact: compact, panelHeight: panelHeight,
                      artworkSize: artworkSize, margins: deckMargins, sidebar: sidebar)
                    .allowsHitTesting(page == nil)
                    .accessibilityHidden(page != nil)

                if page == .library {
                    TrackBrowser(
                        library: library, player: player, deckNumber: nil, compact: false, headerMargins: margins,
                        loading: false, close: { page = .settings },
                        emptyAction: { pickFolder() }, relink: { pickFolder(replacing: $0) }, select: nil,
                        openSampler: { showSampler(fromLibrary: true) }, assignSample: { showSampler(fromLibrary: true, sample: $0) }
                    )
                } else if page == .memos {
                    VStack(spacing: 0) {
                        if sidebar == nil {
                            PlayerHeader(player: player, margins: margins, actionTitle: "Back", actionLabel: "Back from Sampler",
                                         showsRecord: true, action: leaveMemos)
                        }
                        MemoScreen(recorder: memos, player: player, librarySample: $samplerLibrarySample,
                                   confirmExit: $confirmMemoExit, sampleSaved: { _ in
                                       Task { await registerSampleFolder() }
                                   }, close: returnFromSampler)
                        .padding(sidebar == nil ? margins : deckMargins)
                    }
                    .background(Faceplate.metal.ignoresSafeArea())
                    .accessibilityAction(.escape, leaveMemos)

                } else if page == .settings {
                    VStack(spacing: 0) {
                        if sidebar == nil {
                            PlayerHeader(player: player, margins: margins, actionTitle: "Close", actionLabel: "Close settings", showsRecord: true) {
                                page = nil
                            }
                        }
                        SettingsView(
                            player: player, importTracks: { pickFolder() },
                            viewLibrary: { page = .library }, pickRecordingFolder: {
                                folderRequest = .recording
                                pickingFolder = true
                            },
                            openSampler: { showSampler(fromLibrary: false) }, showSampler: settingsShowsSampler
                        )
                        .padding(sidebar == nil ? EdgeInsets() : deckMargins)
                    }
                    .background(Faceplate.metal.ignoresSafeArea())
                    .accessibilityAction(.escape) { page = nil }
                }
            }
            .overlay {
                if let sidebar, page != .library {
                    sidebarNavigation(side: sidebar, bottomInset: safeInsets.bottom,
                                      deckGap: deckInsets.top)
                }
            }
        }
        .background {
            if player.navigationStyle == .sidebar {
                SceneOrientationReader(orientation: $interfaceOrientation)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background(Faceplate.metal.ignoresSafeArea())
        .foregroundStyle(Faceplate.ink)
        .onAppear { player.start() }
        .task {
            if FileManager.default.fileExists(atPath: SampleFiles.folder.path) {
                await registerSampleFolder()
            } else {
                await library.refresh()
            }
        }
        .onChange(of: player.showsTwoDecks) { _, showsTwo in
            if !showsTwo && browserDeck == 1 { browserDeck = nil }
        }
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
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let url = try result.get()
                switch folderRequest {
                case .library(let replacement):
                    Task { await library.addFolder(url, replacing: replacement) }
                case .recording:
                    try player.recorder.setFolder(url)
                }
            } catch {
                player.issue = .init(title: "Couldn't open folder", detail: error.localizedDescription)
            }
        }
        .onChange(of: player.recorder.result) { _, result in
            guard let result, !result.hasPrefix("Saved in ") else { return }
            if page == .memos { memos.message = result }
            else { player.issue = .init(title: "Recording", detail: result) }
        }
        .onChange(of: library.issue) { _, issue in
            guard let issue else { return }
            if page == .memos { memos.message = issue }
            else { player.issue = .init(title: "Track Library", detail: issue) }
            library.clearIssue()
        }
        .alert(item: $player.issue) { issue in
            Alert(title: Text(issue.title), message: Text(issue.detail), dismissButton: .default(Text("OK")))
        }
    }

    private func showSampler(fromLibrary: Bool, sample: URL? = nil) {
        samplerReturnsToLibrary = fromLibrary
        samplerLibrarySample = sample
        page = .memos
    }

    private func registerSampleFolder() async {
        if library.folders.contains(where: {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path ==
                SampleFiles.folder.resolvingSymlinksInPath().standardizedFileURL.path
        }) {
            await library.refresh()
        } else {
            await library.addFolder(SampleFiles.folder)
        }
    }

    private func leaveMemos() {
        guard !memos.exportingSample else { return }
        if memos.state == .armed {
            Task { await memos.finish(on: player, discard: true); returnFromSampler() }
        } else if memos.hasDraft {
            confirmMemoExit = true
        } else if memos.state == .idle {
            memos.stopPlayback(on: player)
            returnFromSampler()
        }
    }

    private func returnFromSampler() {
        confirmMemoExit = false
        samplerLibrarySample = nil
        settingsShowsSampler = true
        page = samplerReturnsToLibrary ? .library : .settings
    }

    private func sidebarNavigation(side: PlayerSidebar.Side, bottomInset: CGFloat, deckGap: CGFloat) -> some View {
        GeometryReader { chrome in
            let railAlignment = side.alignment(in: layoutDirection)
            let actionAlignment: Alignment = railAlignment == .topLeading ? .bottomTrailing : .bottomLeading
            let recordAlignment: Alignment = railAlignment == .topLeading ? .topTrailing : .topLeading
            let controlInset = max(PlayerSidebar.cornerInset, deckGap + bottomInset)
            let controlOffset = -side.tappableBadgeOffset
            let badgeShift = -side.badgeShift
            let showingSettings = page == .settings
            let showingMemos = page == .memos
            PlayerSidebar(player: player, side: side, bottomInset: bottomInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: railAlignment)
                .overlay(alignment: actionAlignment) {
                    PlayerNavigationButton(title: showingMemos ? "Back" : (showingSettings ? "Close" : "Settings"),
                                           label: showingMemos ? "Back from Sampler" : (showingSettings ? "Close settings" : "Settings"),
                                           rotation: .degrees(side.rotation.degrees + 180), badgeShift: badgeShift) {
                        if showingMemos {
                            leaveMemos()
                        } else {
                            settingsShowsSampler = false
                            page = showingSettings ? nil : .settings
                        }
                    }
                    .frame(width: PlayerSidebar.width)
                    .offset(x: controlOffset)
                    .padding(.bottom, controlInset)
                }
                .overlay(alignment: recordAlignment) {
                    if player.recorder.enabled {
                        RecordButton(player: player, rotation: .degrees(side.rotation.degrees + 180), badgeShift: badgeShift)
                            .frame(width: PlayerSidebar.width)
                            .offset(x: controlOffset)
                            .padding(.top, controlInset)
                    }
                }
                .frame(width: chrome.size.width, height: chrome.size.height)
        }
        .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
    }

    private func decks(landscape: Bool, compact: Bool, panelHeight: CGFloat, artworkSize: CGFloat, margins: EdgeInsets,
                       sidebar: PlayerSidebar.Side?) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                if sidebar == nil {
                    PlayerHeader(player: player, margins: margins, actionTitle: "Settings", actionLabel: "Settings", showsRecord: true) {
                        settingsShowsSampler = false
                        page = .settings
                    }
                }

                let deckGap = Faceplate.deckInsets(compact: compact).top
                let layout = landscape ? AnyLayout(HStackLayout(alignment: .top, spacing: deckGap))
                    : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    ForEach(player.visibleDecks, id: \.index) { deck in
                        DeckView(
                            deck: deck, player: player, compact: compact, fillsHeight: landscape, artworkSize: artworkSize
                        ) {
                            browserDeck = deck.index
                        }
                        .accessibilityHidden(browserDeck == deck.index)
                        .overlay {
                            if browserDeck == deck.index {
                                TrackBrowser(
                                    library: library, player: player, deckNumber: deck.number, compact: compact,
                                    loading: deck.isImporting, close: { browserDeck = nil },
                                    emptyAction: { page = .settings }, relink: { pickFolder(replacing: $0) },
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
                            if !landscape && player.showsTwoDecks && deck.index == 0 {
                                Rectangle()
                                    .fill(Faceplate.ink)
                                    .frame(height: 1)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                }
                .padding(margins)
                if player.samplePads.visible {
                    SamplePadStrip(player: player)
                        .padding(margins)
                        .padding(.bottom, deckGap)
                }
            }
            .frame(
                maxWidth: .infinity,
                minHeight: landscape ? panelHeight : nil,
                maxHeight: landscape ? panelHeight : nil,
                alignment: .top
            )
        }
        .scrollBounceBehavior(.basedOnSize)
        .ignoresSafeArea(.container, edges: landscape && !player.samplePads.visible ? .bottom : [])
    }

    private func pickFolder(replacing id: UUID? = nil) {
        folderRequest = .library(replacing: id)
        pickingFolder = true
    }
}

struct PlayerHeader: View {
    let player: DeckPlayer
    let margins: EdgeInsets
    let actionTitle: String
    let actionLabel: String
    var showsRecord = false
    let action: () -> Void
    var body: some View {
        HStack(spacing: 7) {
            PlayerBrand().padding(.vertical, 10)
            if showsRecord, player.recorder.enabled { RecordButton(player: player) }
            Spacer(minLength: 0)
            if player.route.label != nil {
                PlayerOutputStatus(player: player)
            }
            PlayerNavigationButton(title: actionTitle, label: actionLabel, action: action)
        }
        .padding(margins)
        .background(Faceplate.headerGray, ignoresSafeAreaEdges: [.top, .horizontal])
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Faceplate.ink)
                .frame(height: 1)
                .ignoresSafeArea(.container, edges: .horizontal)
        }
    }
}

private struct PlayerBrand: View {
    var body: some View {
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("K.O. Send, file player")
        .accessibilityAddTraits(.isHeader)
    }
}

private struct PlayerNavigationButton: View {
    let title: String
    let label: String
    var rotation: Angle? = nil
    var badgeShift: CGFloat = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let rotation {
                    SidebarBadge(rotation: rotation) { badge }
                        .offset(x: badgeShift)
                } else {
                    badge
                }
            }
            .frame(minWidth: 44, minHeight: 44, alignment: rotation == nil ? .trailing : .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var badge: some View {
        Text(title)
            .modifier(PlayerBadgeStyle(weight: .semibold))
    }
}

private struct RecordButton: View {
    let player: DeckPlayer
    var rotation: Angle? = nil
    var badgeShift: CGFloat = 0

    private var recorder: SidekickRecorder { player.recorder }

    var body: some View {
        Button(action: player.toggleRecording) {
            Group {
                if let rotation {
                    SidebarBadge(rotation: rotation) { badge }
                        .offset(x: badgeShift)
                } else {
                    badge
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(recorder.saving || (!recorder.ready && recorder.startedAt == nil))
        .opacity(recorder.ready || recorder.busy ? 1 : 0.55)
        .accessibilityLabel(recorder.startedAt != nil ? "Stop recording" : "Record")
        .accessibilityHint(recorder.status)
    }

    private var badge: some View {
        HStack(spacing: PlayerBadgeStyle.itemSpacing) {
            Circle()
                .fill(Color(red: 0.78, green: 0.12, blue: 0.17))
                .frame(width: 6, height: 6)
            if let started = recorder.startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let elapsed = Int(max(0, ProcessInfo.processInfo.systemUptime - started))
                    let time = Duration.seconds(elapsed).formatted(.time(pattern: elapsed >= 3600 ? .hourMinuteSecond : .minuteSecond))
                    Text("Stop \(time)")
                }
            } else {
                Text(recorder.saving ? "Saving" : "Record")
            }
        }
        .modifier(PlayerBadgeStyle())
    }
}

private struct PlayerBadgeStyle: ViewModifier {
    static let fontSize: CGFloat = 10
    static let height: CGFloat = 26
    static let itemSpacing: CGFloat = 6
    var weight: Font.Weight = .medium

    func body(content: Content) -> some View {
        content
            .font(Faceplate.label(Self.fontSize, weight: weight))
            .textCase(.uppercase)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(height: Self.height)
            .background { Rectangle().fill(Faceplate.key) }
            .overlay { Rectangle().strokeBorder(Faceplate.ink) }
    }
}

private struct PlayerOutputStatus: View {
    let player: DeckPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if let label = player.route.label { outputStatus(label) }
            if player.route == .wiredReady { WiredVolumeReadout() }
        }
    }

    private func outputStatus(_ label: String) -> some View {
        let status = label.uppercased()
        let statusWidth = (status as NSString).size(withAttributes: [
            .font: UIFont.monospacedSystemFont(ofSize: PlayerBadgeStyle.fontSize, weight: .medium)
        ]).width.rounded(.up)

        return HStack(spacing: PlayerBadgeStyle.itemSpacing) {
            Rectangle()
                .fill(player.route.isConnected ? Color(red: 0, green: 0.45, blue: 0.42) : Faceplate.orange)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            if player.audioOutput == .usb {
                Text("EP–136").fontWeight(.bold)
            }
            Text(status)
                .fixedSize()
                .contentTransition(.opacity)
                .frame(width: statusWidth, alignment: .leading)
                .clipped()
        }
        .modifier(PlayerBadgeStyle())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: player.route)
        .accessibilityElement(children: .combine)
    }

}

private struct PlayerSidebar: View {
    static let width: CGFloat = 58
    static let cornerInset: CGFloat = 32
    private static let wordmarkInset: CGFloat = 50
    private static let brandScale: CGFloat = 0.92

    enum Side: Equatable {
        case left, right

        init?(interfaceOrientation: UIInterfaceOrientation) {
            switch interfaceOrientation {
            case .landscapeLeft: self = .left
            case .landscapeRight: self = .right
            default: return nil
            }
        }

        func alignment(in direction: LayoutDirection) -> Alignment {
            (self == .left) == (direction == .leftToRight) ? .topLeading : .topTrailing
        }

        var rotation: Angle { .degrees(self == .left ? -90 : 90) }
        var tappableBadgeOffset: CGFloat { self == .left ? 7 : -7 }
        var badgeShift: CGFloat { self == .left ? 5 : -5 }
    }

    let player: DeckPlayer
    let side: Side
    let bottomInset: CGFloat
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        ViewThatFits(in: .vertical) {
            contents(scale: 1)
            contents(scale: 0.8)
            contents(scale: 0.64)
        }
        .padding(.top, side == .right ? Self.wordmarkInset : Self.cornerInset)
        .padding(.bottom, max(side == .left ? Self.wordmarkInset : Self.cornerInset, bottomInset + 8))
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .background(Faceplate.headerGray, ignoresSafeAreaEdges: [.top, .bottom])
        .overlay(alignment: side.alignment(in: layoutDirection) == .topLeading ? .trailing : .leading) {
            Rectangle().fill(Faceplate.ink).frame(width: 1)
                .allowsHitTesting(false)
        }
    }

    private func contents(scale: CGFloat) -> some View {
        let wordmark = RailLabelLayout(scale: scale * Self.brandScale) {
            PlayerBrand()
                .scaleEffect(scale * Self.brandScale)
                .rotationEffect(side.rotation)
        }
        .offset(x: side == .left ? 3 : -3)

        return VStack(spacing: 2) {
            if side == .right { wordmark } else { status }
            Spacer(minLength: 8)
            if side == .left { wordmark } else { status }
        }
    }

    @ViewBuilder
    private var status: some View {
        if player.route.label != nil {
            SidebarBadge(rotation: side.rotation) {
                PlayerOutputStatus(player: player)
            }
            .offset(x: side.tappableBadgeOffset + side.badgeShift)
        }
    }
}

private struct SidebarBadge<Content: View>: View {
    let rotation: Angle
    @ViewBuilder let content: () -> Content

    var body: some View {
        RailLabelLayout(scale: 0.8) {
            content()
                .fixedSize()
                .scaleEffect(0.8)
                .rotationEffect(rotation)
        }
    }
}

private struct RailLabelLayout: Layout {
    let scale: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let label = subviews.first else { return .zero }
        let size = label.sizeThatFits(.unspecified)
        return CGSize(width: size.height * scale, height: size.width * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .unspecified)
    }
}

private struct SceneOrientationReader: UIViewControllerRepresentable {
    @Binding var orientation: UIInterfaceOrientation

    func makeUIViewController(context: Context) -> Reader {
        let reader = Reader()
        reader.start()
        return reader
    }

    func updateUIViewController(_ reader: Reader, context: Context) {
        reader.onChange = { value in
            if orientation != value { orientation = value }
        }
        reader.report()
    }

    static func dismantleUIViewController(_ reader: Reader, coordinator: ()) {
        reader.stop()
    }

    final class Reader: UIViewController {
        var onChange: ((UIInterfaceOrientation) -> Void)?

        func start() {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            NotificationCenter.default.addObserver(self, selector: #selector(report),
                                                   name: UIDevice.orientationDidChangeNotification, object: nil)
        }

        func stop() {
            onChange = nil
            NotificationCenter.default.removeObserver(self)
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            report()
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            report()
        }

        override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.report() }
        }

        @objc func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let orientation = viewIfLoaded?.window?.windowScene?.effectiveGeometry.interfaceOrientation else { return }
                onChange?(orientation)
            }
        }
    }
}

private struct WiredVolumeReadout: View {
    private static let session = AVAudioSession.sharedInstance()
    private static let updates = session
        .publisher(for: \.outputVolume, options: [.new])
        .receive(on: DispatchQueue.main)

    @State private var volume: Float = 0

    var body: some View {
        let percent = Int((volume * 100).rounded())
        let segmentCount = 8
        let filledSegments = Int((volume * Float(segmentCount)).rounded())

        HStack(spacing: 5) {
            Image(systemName: volume == 0 ? "speaker.slash" : "speaker.wave.2")
                .frame(width: 14)
            HStack(spacing: 2) {
                ForEach(0 ..< segmentCount, id: \.self) { index in
                    Rectangle()
                        .fill(index < filledSegments ? Faceplate.orange : Faceplate.rail)
                        .frame(width: 3, height: 8)
                }
            }
            Text("\(percent)%")
                .frame(width: 26, alignment: .trailing)
        }
        .modifier(PlayerBadgeStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("iPhone output volume")
        .accessibilityValue(Text("\(percent)%"))
        .onAppear { volume = Self.session.outputVolume }
        .onReceive(Self.updates) { volume = $0 }
    }
}

private struct DeckView: View {
    private static let tapTempoIdleInterval: TimeInterval = 2

    private enum TransportAction: String {
        case play = "Play", pause = "Pause", cancel = "Cancel"

        var icon: String {
            switch self {
            case .play: "play.fill"
            case .pause: "pause.fill"
            case .cancel: "xmark"
            }
        }
    }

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
    @State private var tempoResetFlashTask: Task<Void, Never>?
    @State private var flashesTempoReset = false
    @State private var lastTempoTap: TimeInterval?
    @State private var tapIntervals: [TimeInterval] = []
    @State private var tapTempoTask: Task<Void, Never>?
    @State private var tapsSetBaseline = false

    private var isListeningForTempo: Bool { tapIntervals.count >= 3 }
    private var platterIsOrange: Bool { flashesTempoReset || isListeningForTempo }

    private var spacing: CGFloat { Faceplate.deckInsets(compact: compact).top }
    private var usesSingleDeckLayout: Bool { fillsHeight && !player.showsTwoDecks }
    private var elapsed: Double {
        if let jogDrag { return jogDrag.position }
        if let waveformScrub, liveSeek != nil { return waveformScrub.position }
        return deck.position
    }
    private var duration: Double { deck.track?.duration ?? 0 }
    private var secondsRemaining: Double { max(0, duration - elapsed).rounded(.up) }
    private var remainingTime: String { timecode(secondsRemaining) }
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

    private var showsPlayback: Bool {
        liveSeek?.resumesPlayback ?? (deck.isResumingSeek || (deck.isPlaying && !deck.isCuePreviewing))
    }

    private var transportAction: TransportAction {
        if let liveSeek { return liveSeek.resumesPlayback ? .pause : .play }
        if deck.isCuePreviewing { return .play }
        if deck.isResumingSeek { return .pause }
        if deck.isPreparing || deck.isWaitingForBeat || deck.isAdvancing { return .cancel }
        return deck.isPlaying ? .pause : .play
    }

    var body: some View {
        Group {
            if usesSingleDeckLayout {
                singleDeckLayout
            } else {
                VStack(spacing: spacing) {
                    trackDisplay
                    dialPlate

                    HStack(spacing: spacing) {
                        playKey
                        cueKey
                    }
                }
            }
        }
        .padding(.top, spacing)
        .padding(.bottom, spacing + KeyStyle.shadowOffset)
        .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil)
        .onChange(of: deck.track) {
            cancelLiveSeek()
            cancelJogZoom()
            cancelTempoResetFlash()
            cancelTapTempo()
            jogRotation = 0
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
            cancelTempoResetFlash()
            cancelTapTempo()
            player.releaseCue(deck)
        }
    }

    private var singleDeckLayout: some View {
        GeometryReader { geometry in
            let transportWidth = min(132, max(76, geometry.size.width * 0.16))

            VStack(spacing: spacing) {
                trackDisplay
                HStack(spacing: spacing) {
                    playKey.frame(width: transportWidth)
                    dialPlate
                    cueKey.frame(width: transportWidth)
                }
            }
            .frame(height: geometry.size.height)
        }
    }

    private var playKey: some View {
        let action = transportAction
        return TransportKey(
            enabled: deck.track != nil && player.route.canPlay,
            name: "\(action.rawValue) deck \(deck.number)",
            value: deck.isAdvancing ? "Loading next track" : (deck.isWaitingForBeat ? "Waiting for beat" : nil),
            style: KeyStyle(
                primary: true, playing: showsPlayback, fillsHeight: usesSingleDeckLayout
            ),
            press: pressPlay
        ) {
            Label(action.rawValue, systemImage: action.icon)
        }
    }

    private func pressPlay() {
        let pausingSeek = liveSeek?.resumesPlayback == true
        cancelLiveSeek(keepingWaveform: true)
        if pausingSeek, !deck.isPlaying && !deck.isPreparing { return }
        player.toggle(deck)
    }

    private var cueKey: some View {
        TransportKey(
            enabled: deck.track != nil && player.route.canPlay,
            name: "Cue deck \(deck.number)",
            value: deck.cuePosition.map { timecode($0) },
            style: KeyStyle(
                playing: cueLight && (deck.isAtCue || deck.isCuePreviewing), fillsHeight: usesSingleDeckLayout
            ),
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

            VStack(alignment: .trailing, spacing: 1) {
                Text(deck.track == nil ? "–:––" : timecode(duration))
                    .font(Faceplate.label())
                    .foregroundStyle(Faceplate.screenMuted)
                if deck.track != nil {
                    Text(secondsRemaining > 0 ? "−\(remainingTime)" : remainingTime)
                        .font(Faceplate.label(19, weight: .bold))
                }
            }
            .fixedSize()
            .accessibilityHidden(true)
            if player.isLoadLocked(deck) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Faceplate.screenMuted)
                    .accessibilityHidden(true)
            }
        }
        .frame(height: artworkSize)
    }

    private var trackDisplay: some View {
        VStack(spacing: 0) {
            Button(action: load) {
                trackInfo
                    .padding(.horizontal, 7)
                    .padding(.top, Faceplate.trackInfoTopInset)
                    .padding(.bottom, Faceplate.trackInfoBottomInset)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(deck.isImporting || player.isLoadLocked(deck))
            .accessibilityLabel("Load track on deck \(deck.number)")
            .accessibilityValue([
                deck.metadata?.title ?? deck.track?.name,
                deck.metadata?.artist,
                deck.track.map { "Duration \(timecode($0.duration)), time remaining \(remainingTime)" }
            ].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(player.isLoadLocked(deck) ? "Pause the deck to load a track." : "Choose a track from the library.")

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
            .frame(height: player.samplePads.visible && fillsHeight ? 42 : 52)
            .padding(.horizontal, 7)
        }
        .padding(.bottom, 3)
        .background(Faceplate.screen)
        .overlay { Rectangle().strokeBorder(Faceplate.ink, lineWidth: 1).allowsHitTesting(false) }
        .foregroundStyle(Faceplate.screenInk)
    }

    private var dialPlate: some View {
        let minimumHeight: CGFloat = fillsHeight ? (player.samplePads.visible ? 92 : 112) : 174
        return ZStack {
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
                let sideClearance = usesSingleDeckLayout ? TempoFader.columnWidth + 2 * spacing : 6
                let diameter = min(geometry.size.width - 2 * sideClearance, geometry.size.height - 12)
                dial(diameter: max(0, diameter))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minHeight: minimumHeight, maxHeight: fillsHeight ? .infinity : minimumHeight)
        .background(Faceplate.plate)
        .overlay { Rectangle().strokeBorder(Faceplate.caseLine.opacity(0.55), lineWidth: 1).allowsHitTesting(false) }
        .overlay(alignment: .trailing) {
            if usesSingleDeckLayout {
                TempoFader(deck: deck, range: player.tempoRange.bounds, fillsColumn: true) {
                    player.setManualTempo(deck, ratio: $0)
                }
                .padding(spacing)
            } else {
                HStack(spacing: 0) {
                    if player.showsTwoDecks { syncControls }
                    Spacer(minLength: 0)
                    TempoFader(deck: deck, range: player.tempoRange.bounds) {
                        player.setManualTempo(deck, ratio: $0)
                    }
                }
                .padding(.vertical, spacing)
            }
        }
    }

    private var syncControls: some View {
        VStack(spacing: spacing) {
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

    private var bpmReadout: some View {
        let precision = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0 ... 1))
        let current = deck.effectiveBPM?.formatted(precision)
        let original = deck.originalBPM?.formatted(precision)
        let adjusted = deck.tempoRatio != 1
        let change = adjusted ? tempoChangeLabel(deck.tempoRatio) : "0%"
        let description = [
            current.map { "\($0) BPM" } ?? "Tempo unavailable",
            isListeningForTempo ? "Listening for tempo taps" : original.map { "originally \($0) BPM" },
            "\(change) from original tempo"
        ].compactMap { $0 }.joined(separator: ", ")

        return VStack(spacing: 1) {
            Text("BPM")
                .font(Faceplate.label(10, weight: .semibold))
                .foregroundStyle(platterIsOrange ? Faceplate.ink : Faceplate.screenMuted)
            Text(current ?? "—")
                .font(Faceplate.label(compact ? 24 : 28, weight: .bold))
                .foregroundStyle(platterIsOrange ? Faceplate.ink : Faceplate.screenInk)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(change)
                .font(Faceplate.label(10, weight: .semibold))
                .foregroundStyle(platterIsOrange ? Faceplate.ink : (adjusted ? Faceplate.orange : Faceplate.screenMuted))
                .opacity(deck.track == nil ? 0 : 1)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            LongPressGesture().exclusively(before: TapGesture())
                .onEnded { gesture in
                    guard !isDraggingPlatter else { return }
                    switch gesture {
                    case .first: resetTempo()
                    case .second: tapPlatter()
                    }
                },
            including: deck.track == nil ? .none : .all
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("BPM, deck \(deck.number)")
        .accessibilityValue(description)
        .accessibilityAction(named: Text("Tap tempo"), tapPlatter)
        .accessibilityAction(named: Text("Reset tempo"), resetTempo)
        .accessibilityHidden(deck.track == nil)
    }

    private func dial(diameter: CGFloat) -> some View {
        let centerInset: CGFloat = usesSingleDeckLayout ? 19 : 13
        return ZStack {
            Circle().fill(Faceplate.key).strokeBorder(Faceplate.caseLine)
            PlatterRing(
                elapsed: elapsed,
                duration: duration,
                beatGrid: deck.beatGrid,
                tickRotation: jogRotation + (jogDrag?.rotation ?? 0),
                isSpinning: deck.isPlaying && liveSeek == nil,
                wideRing: usesSingleDeckLayout
            )
            Circle().fill(platterIsOrange ? Faceplate.orange : Faceplate.screen).padding(centerInset)
            Circle().strokeBorder(Faceplate.caseLine, lineWidth: 3).padding(centerInset - 1)

            if deck.track != nil {
                Color.clear.contentShape(Circle())
                    .simultaneousGesture(TapGesture().onEnded { _ in tapPlatter() })
                    .accessibilityElement()
                    .accessibilityLabel("Jog platter, deck \(deck.number)")
                    .accessibilityValue("Time remaining \(remainingTime)")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: player.jog(deck, by: 0.25)
                        case .decrement: player.jog(deck, by: -0.25)
                        @unknown default: break
                        }
                    }
            }

            bpmReadout.padding(.horizontal, centerInset + 6)
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .gesture(platterGesture(diameter: diameter), including: deck.track == nil ? .none : .all)
        .onChange(of: isDraggingPlatter) { _, dragging in
            if !dragging { finishPlatterJog() }
        }
    }

    private func resetTempo() {
        guard deck.track != nil, !isListeningForTempo else { return }
        cancelTapTempo()
        player.setManualTempo(deck, ratio: 1)
        cancelTempoResetFlash()
        flashesTempoReset = true
        let steady = reduceMotion
        tempoResetFlashTask = Task {
            do {
                try await Task.sleep(for: steady ? .milliseconds(500) : .milliseconds(140))
                flashesTempoReset = false
                if !steady {
                    try await Task.sleep(for: .milliseconds(120))
                    flashesTempoReset = true
                    try await Task.sleep(for: .milliseconds(140))
                    flashesTempoReset = false
                }
                tempoResetFlashTask = nil
            } catch {
                // A new reset or leaving the platter cancels the previous confirmation.
            }
        }
    }

    private func cancelTempoResetFlash() {
        tempoResetFlashTask?.cancel()
        tempoResetFlashTask = nil
        flashesTempoReset = false
    }

    private func tapPlatter() {
        guard deck.track != nil, !isDraggingPlatter else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastTempoTap {
            let interval = now - lastTempoTap
            if interval >= Self.tapTempoIdleInterval {
                cancelTapTempo()
            } else if interval >= 0.2 {
                if tapIntervals.count == 6 { tapIntervals.removeFirst() }
                tapIntervals.append(interval)
                if isListeningForTempo {
                    let bpm = 60 * Double(tapIntervals.count) / tapIntervals.reduce(0, +)
                    player.setTappedBPM(bpm, on: deck, setsBaseline: tapsSetBaseline)
                }
            }
        }
        if lastTempoTap == nil { tapsSetBaseline = deck.originalBPM == nil }
        lastTempoTap = now
        guard isListeningForTempo else { return }
        tapTempoTask?.cancel()
        tapTempoTask = Task {
            do {
                try await Task.sleep(for: .seconds(Self.tapTempoIdleInterval))
                try Task.checkCancellation()
                cancelTapTempo()
            } catch {
                // The latest tap restarts the timeout.
            }
        }
    }

    private func cancelTapTempo() {
        tapTempoTask?.cancel()
        tapTempoTask = nil
        lastTempoTap = nil
        tapIntervals = []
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
        if deck.beatGrid == nil {
            jogRotation = (jogRotation + drag.rotation).truncatingRemainder(dividingBy: 360)
        }
        if liveSeek?.lastPosition == nil, drag.rotation == 0 {
            cancelLiveSeek()
            return
        }
        finishLiveSeek(at: drag.position)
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
        finishLiveSeek(at: player.quantizedPosition(scrub.position, on: deck, duration: duration))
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
    let wideRing: Bool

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
            flashesOnBeats: beatGrid != nil && isSpinning && !reduceMotion,
            wideRing: wideRing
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
    let wideRing: Bool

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
            let tickScale: CGFloat = wideRing ? 1.5 : 1
            let pulse = beatFlash
            let strength = CGFloat(pulse?.strength ?? 0)
            var ticks = Path()
            var flash = Path()
            for tick in 0 ..< 36 {
                let angle = (Double(tick) * 10 + tickRotation) * .pi / 180
                let dx = sin(angle)
                let dy = cos(angle)
                let tickLength: CGFloat = tick.isMultiple(of: 9) ? 6 : 3
                let inner = outer - tickLength * tickScale - (wideRing ? 2 : 0)
                let start = CGPoint(x: center.x + outer * dx, y: center.y - outer * dy)
                let end = CGPoint(x: center.x + inner * dx, y: center.y - inner * dy)
                ticks.move(to: start)
                ticks.addLine(to: end)
                if tick == pulse?.tick {
                    let reach = strength * tickScale
                    flash.move(to: CGPoint(x: start.x + 3 * reach * dx, y: start.y - 3 * reach * dy))
                    flash.addLine(to: CGPoint(x: end.x - 0.75 * reach * dx, y: end.y + 0.75 * reach * dy))
                }
            }
            context.stroke(ticks, with: .color(Faceplate.caseLine), lineWidth: 1)
            context.stroke(
                flash, with: .color(Faceplate.orange.opacity(strength)), lineWidth: 1 + 2.25 * strength * tickScale
            )

            if showsDot {
                // The dot waits at the top until the first detected beat.
                let angle = max(0, rotation) * .pi / 180
                let radius = center.x - (wideRing ? 9.5 : 6.5)
                let dotSize: CGFloat = wideRing ? 13 : 9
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

struct Waveform: View {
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
            let barCount = max(1, Int(size.width / 2.3))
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
    static let columnWidth: CGFloat = 44

    let deck: DeckPlayer.Deck
    let range: ClosedRange<Double>
    var fillsColumn = false
    let adjust: (Double) -> Void

    private var enabled: Bool { deck.track != nil }

    var body: some View {
        GeometryReader { geometry in
            let railWidth: CGFloat = fillsColumn ? geometry.size.width : 26
            let center = fillsColumn ? geometry.size.width / 2 : geometry.size.width - 6 - railWidth / 2
            let top: CGFloat = 15
            let travel = max(1, geometry.size.height - 2 * top)
            let ratio = min(max(deck.tempoRatio, range.lowerBound), range.upperBound)
            let fraction = (ratio - range.lowerBound) / (range.upperBound - range.lowerBound)

            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Faceplate.rail)
                    .strokeBorder(Faceplate.caseLine, lineWidth: 1)
                    .frame(width: railWidth, height: geometry.size.height)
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
        .frame(width: fillsColumn ? Self.columnWidth : 65)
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

private struct DialKeyStyle: ButtonStyle {
    let active: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Faceplate.label(11, weight: .bold))
            .textCase(.uppercase)
            .foregroundStyle(Faceplate.ink.opacity(enabled ? 1 : 0.5))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(active ? Faceplate.orange : Faceplate.key)
            .overlay { Rectangle().strokeBorder(Faceplate.caseLine, lineWidth: 1) }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
    }
}

struct TransportKey<Label: View>: View {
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

struct KeyStyle {
    static let shadowOffset: CGFloat = 2

    var primary = false
    var playing = false
    var fillsHeight = false
    var minimumHeight: CGFloat = 52
    var padPlayback: PadPlaybackFill?

    func face(_ label: some View, pressed: Bool, enabled: Bool) -> some View {
        label
            .labelStyle(.titleAndIcon)
            .font(Faceplate.label(11, weight: .bold))
            .textCase(.uppercase)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, minHeight: minimumHeight, maxHeight: fillsHeight ? .infinity : nil)
            .foregroundStyle(Faceplate.ink.opacity(enabled ? 1 : 0.55))
            .background {
                (playing ? Faceplate.orange : primary ? Faceplate.rail : Faceplate.key)
                    .overlay { padPlayback }
            }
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
    String(format: "%+.1f%%", locale: Locale.current, (ratio - 1) * 100)
}
