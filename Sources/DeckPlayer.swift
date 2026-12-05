import AVFoundation
import Foundation
import MediaPlayer
import Observation
import UIKit

@MainActor @Observable
final class DeckPlayer {
    private static let supportedTempoRange = 0.25 ... 4.0

    @MainActor @Observable
    final class Deck {
        let index: UInt32
        var track: LocalTrack?
        var metadata: TrackMetadata?
        var waveform: [Float] = []
        var bpm: Int?
        var beatGrid: BeatGrid?
        fileprivate var tappedOriginalBPM: Double?
        fileprivate(set) var tempoRatio = 1.0
        fileprivate(set) var isTempoSynced = false
        var position: Double = 0
        var isPlaying = false
        var isPreparing = false
        fileprivate(set) var isResumingSeek = false
        var isWaitingForBeat = false
        var isImporting = false
        fileprivate var pendingAdvance: UUID?
        fileprivate(set) var cuePosition: Double?
        fileprivate(set) var isCuePreviewing = false

        @ObservationIgnored fileprivate var libraryTrackID: UUID?
        @ObservationIgnored fileprivate weak var library: TrackLibrary?
        @ObservationIgnored fileprivate var normalPlaybackStart: UInt64 = 0
        @ObservationIgnored fileprivate var nowPlayingOrder: UInt64 = 0
        @ObservationIgnored fileprivate var pump: StreamPump?
        @ObservationIgnored fileprivate var stream: PCMStream?
        @ObservationIgnored fileprivate var streamStart: Double = 0
        @ObservationIgnored fileprivate var pendingStart: UUID?
        @ObservationIgnored fileprivate var bufferedSampleRate: Double?
        @ObservationIgnored fileprivate var startOnMasterBeat = false
        @ObservationIgnored fileprivate var hasManualTempo = false

        init(index: UInt32) { self.index = index }

        var originalBPM: Double? {
            if let tappedOriginalBPM { return tappedOriginalBPM }
            if let beatGrid { return 60 / beatGrid.interval }
            return bpm.map(Double.init)
        }

        var effectiveBPM: Double? { originalBPM.map { $0 * tempoRatio } }

        var isAtCue: Bool {
            guard let cuePosition, !isPlaying, !isPreparing else { return false }
            return abs(position - cuePosition) < 0.001
        }

        var number: Int { Int(index) + 1 }
        var isAdvancing: Bool { pendingAdvance != nil }
    }

    enum RouteState: Equatable {
        case local, waitingForUSB, stereoOnly, ready, wiredReady, waitingForWire, interrupted, unavailable

        var canPlay: Bool { self == .local || self == .ready || self == .wiredReady }
        var isConnected: Bool { self == .ready || self == .wiredReady }

        var label: String? {
            switch self {
            case .local: nil
            case .waitingForUSB: "Connect via USB-C"
            case .stereoOnly: "Set USB to Multi"
            case .ready: "Connected"
            case .wiredReady: "Wired output ready"
            case .waitingForWire: "Connect wired adapter"
            case .interrupted: "Audio paused"
            case .unavailable: "Audio unavailable"
            }
        }
    }

    enum DeckLayout: String, CaseIterable {
        case single = "Single"
        case dual = "Dual"
    }

    enum TempoRange: String, CaseIterable {
        case standard, wide

        var bounds: ClosedRange<Double> {
            switch self {
            case .standard: 0.90 ... 1.10
            case .wide: 0.50 ... 1.50
            }
        }

        var label: String {
            switch self {
            case .standard: "Standard · ±10%"
            case .wide: "Wide · ±50%"
            }
        }
    }

    enum PlaybackMode: String, CaseIterable {
        case single = "Single", continuous = "Continuous"
    }

    enum NavigationStyle: String, CaseIterable {
        case header = "Header", sidebar = "Sidebar"
    }

    enum AudioOutput: String, CaseIterable {
        case iphone = "iPhone"
        case usb = "USB"
        case wired = "3.5 mm"

        var initialRoute: RouteState {
            switch self {
            case .iphone: .local
            case .usb: .waitingForUSB
            case .wired: .waitingForWire
            }
        }
    }

    struct Issue: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
    }

    private struct OutputFormat: Equatable {
        let uid: String
        let sampleRate: Double
        let channels: UInt32
        let separatesDecks: Bool
    }

    let recorder: SidekickRecorder
    let samplePads: SamplerPads
    private(set) var memoOwnsAudio = false
    let decks = [Deck(index: 0), Deck(index: 1)]
    private(set) var deckLayout: DeckLayout
    private(set) var audioOutput: AudioOutput
    private(set) var quantizeEnabled: Bool
    private(set) var tempoRange: TempoRange
    private(set) var autoCueEnabled: Bool
    private(set) var playbackMode: PlaybackMode
    private(set) var navigationStyle: NavigationStyle
    private(set) var loadLockEnabled: Bool
    private(set) var preventSleepEnabled: Bool
    var showsTwoDecks: Bool { deckLayout == .dual && audioOutput != .wired }
    var visibleDecks: ArraySlice<Deck> { decks.prefix(showsTwoDecks ? 2 : 1) }
    private(set) var masterDeckIndex: UInt32?
    private(set) var route: RouteState
    var issue: Issue?
    private(set) var playedTracks: Set<UUID> = []

    @ObservationIgnored private let session = AVAudioSession.sharedInstance()
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var recordingSession = false
    @ObservationIgnored private var capture: CaptureBuffer?
    @ObservationIgnored private var capturePortUID: String?
    @ObservationIgnored private var captureChannelCount: UInt32 = 0
    @ObservationIgnored private var captureFailure: String?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var outputFormat: OutputFormat?
    @ObservationIgnored private var output: OpaquePointer?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var idleOutputTask: Task<Void, Never>?
    @ObservationIgnored private var loadedPadAssignments = false
    @ObservationIgnored private var retiredPads: [(buffer: PadBuffer, epoch: UInt64)] = []
    @ObservationIgnored private var retired: [(stream: PCMStream, epoch: UInt64)] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var playbackOrder: UInt64 = 0
    @ObservationIgnored private var mediaCommandTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var nowPlayingSnapshot: NowPlayingSnapshot?

    private struct NowPlayingSnapshot {
        let track: LocalTrack
        let position: Double
        let rate: Double
        let uptime: TimeInterval
    }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        recorder = SidekickRecorder(preferences: preferences)
        samplePads = SamplerPads(preferences: preferences)
        quantizeEnabled = preferences.object(forKey: "quantizeEnabled") as? Bool ?? true
        tempoRange = preferences.string(forKey: "tempoRange").flatMap(TempoRange.init(rawValue:)) ?? .standard
        autoCueEnabled = preferences.bool(forKey: "autoCueEnabled")
        playbackMode = preferences.string(forKey: "playbackMode").flatMap(PlaybackMode.init(rawValue:)) ?? .single
        navigationStyle = preferences.string(forKey: "navigationStyle").flatMap(NavigationStyle.init(rawValue:)) ?? .header
        loadLockEnabled = preferences.bool(forKey: "loadLockEnabled")
        preventSleepEnabled = preferences.bool(forKey: "preventSleepEnabled")
        deckLayout = preferences.string(forKey: "deckLayout").flatMap(DeckLayout.init(rawValue:)) ?? .dual
        let savedOutput = preferences.string(forKey: "audioOutput")
        let output = savedOutput == "Wired to CH1" ? .wired : savedOutput.flatMap(AudioOutput.init(rawValue:)) ?? .usb
        audioOutput = output
        route = output.initialRoute
        recorder.onTakeFinished = { [weak self] in self?.stopIfIdle() }
    }

    deinit {
        for (command, target) in mediaCommandTargets { command.removeTarget(target) }
        idleOutputTask?.cancel()
        ticker?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let output { DDOutputDestroy(output) }
    }

    func setDeckLayout(_ layout: DeckLayout) {
        guard layout != deckLayout else { return }
        deckLayout = layout
        preferences.set(layout.rawValue, forKey: "deckLayout")
        if !showsTwoDecks { enterSingleDeck() }
        primeOutput()
    }

    func setQuantize(_ enabled: Bool) {
        quantizeEnabled = enabled
        preferences.set(enabled, forKey: "quantizeEnabled")
    }

    func setTempoRange(_ range: TempoRange) {
        tempoRange = range
        preferences.set(range.rawValue, forKey: "tempoRange")
    }

    func setAutoCue(_ enabled: Bool) {
        autoCueEnabled = enabled
        preferences.set(enabled, forKey: "autoCueEnabled")
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        playbackMode = mode
        preferences.set(mode.rawValue, forKey: "playbackMode")
        if mode == .single {
            for deck in decks where deck.isAdvancing { deck.pendingAdvance = nil }
            stopIfIdle()
        }
    }

    func setPreventSleep(_ enabled: Bool) {
        preventSleepEnabled = enabled
        preferences.set(enabled, forKey: "preventSleepEnabled")
    }

    func setLoadLock(_ enabled: Bool) {
        loadLockEnabled = enabled
        preferences.set(enabled, forKey: "loadLockEnabled")
    }

    func setNavigationStyle(_ style: NavigationStyle) {
        navigationStyle = style
        preferences.set(style.rawValue, forKey: "navigationStyle")
    }

    func setRecordMode(_ enabled: Bool) {
        recorder.setEnabled(enabled)
        captureFailure = nil
        updateRecordingRoute()
        if enabled, recorder.permission == .undetermined {
            Task {
                await recorder.requestPermission()
                updateRecordingRoute()
            }
        }
    }

    func toggleRecording() {
        guard !memoOwnsAudio else { return }
        if recorder.startedAt != nil {
            recorder.stop()
        } else if let capture, let outputFormat, validCaptureRoute {
            recorder.start(using: capture, sampleRate: outputFormat.sampleRate)
        }
    }

    func setAudioOutput(_ selection: AudioOutput) {
        guard selection != audioOutput, !recorder.busy else { return }
        suspendOutput()
        if recordingSession { resetRecordingSession() }
        captureFailure = nil
        audioOutput = selection
        preferences.set(selection.rawValue, forKey: "audioOutput")
        if !showsTwoDecks { enterSingleDeck() }
        route = interrupted ? .interrupted : selection.initialRoute
        refreshRoute(probe: true, forPlayback: keepsOutputPrimed)
        primeOutput()
    }

    private func enterSingleDeck() {
        pauseTransport(on: decks[1])
        masterDeckIndex = nil
        for deck in decks {
            setFollowing(false, on: deck)
            deck.startOnMasterBeat = false
        }
    }

    func start() {
        foreground = true
        restorePadAssignments()
        recorder.updatePermission()
        captureFailure = nil
        if observers.isEmpty {
            registerMediaCommands()
            observe(AVAudioSession.routeChangeNotification) { [weak self] notification in
                guard let self else { return }
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let attached = reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
                let detached = reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                guard !memoOwnsAudio, active || (foreground && (attached || detached)) else { return }
                if attached || detached { captureFailure = nil }
                if detached, let outputFormat,
                   !session.currentRoute.outputs.contains(where: { $0.uid == outputFormat.uid }) {
                    suspendOutput(recordingReason: "Sidekick disconnected.")
                }
                refreshRoute(probe: attached || detached)
                updateRecordingRoute()
                primeOutput()
            }
            observe(AVAudioSession.interruptionNotification) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let interruption = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                self?.handleInterruption(interruption)
            }
            observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
                guard let self else { return }
                if memoOwnsAudio {
                    interrupted = false
                    return
                }
                suspendOutput(recordingReason: "Audio services restarted.")
                resetRecordingSession()
                captureFailure = nil
                active = false
                configured = false
                interrupted = false
                refreshRoute(probe: audioOutput != .iphone, forPlayback: keepsOutputPrimed)
                primeOutput()
            }
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        }
        refreshRoute(probe: true, forPlayback: keepsOutputPrimed)
        updateRecordingRoute()
        primeOutput()
    }

    func isLoadLocked(_ deck: Deck) -> Bool {
        loadLockEnabled && (deck.isPlaying || deck.isPreparing || deck.isResumingSeek || deck.isCuePreviewing)
    }

    func loadTrack(_ id: UUID, from library: TrackLibrary, on deck: Deck) async -> Bool {
        guard !deck.isImporting, !isLoadLocked(deck) else { return false }
        deck.isImporting = true
        defer { deck.isImporting = false }
        do {
            let selected = try await library.load(id)
            let cue = await initialCue(for: selected.track)
            guard !isLoadLocked(deck), deck.index == 0 || showsTwoDecks else { return false }
            install(selected, cue: cue, from: library, on: deck)
            if !active, keepsOutputPrimed { refreshRoute(forPlayback: true) }
            primeOutput()
            return true
        } catch {
            issue = Issue(title: "Couldn't load track", detail: error.localizedDescription)
            return false
        }
    }

    private func initialCue(for track: LocalTrack) async -> Double {
        guard autoCueEnabled else { return 0 }
        return await Task.detached(priority: .userInitiated) {
            (try? track.firstAudiblePosition()) ?? 0
        }.value
    }

    private func install(_ selected: LibraryDeckTrack, cue: Double, from library: TrackLibrary, on deck: Deck) {
        clearStream(on: deck)
        if masterDeckIndex == deck.index {
            for follower in decks where follower.index != deck.index { setFollowing(false, on: follower) }
        }
        setFollowing(false, on: deck)
        deck.hasManualTempo = false
        setTempoRatio(1, on: deck)
        deck.track = selected.track
        deck.nowPlayingOrder = 0
        deck.library = library
        deck.libraryTrackID = selected.id
        deck.metadata = selected.analysis.metadata
        deck.position = cue
        deck.cuePosition = cue
        deck.waveform = selected.peaks
        deck.bpm = selected.analysis.bpm
        deck.beatGrid = selected.analysis.beatGrid
        deck.tappedOriginalBPM = nil
        publishNowPlaying()
    }

    func toggle(_ deck: Deck) {
        guard !memoOwnsAudio else { return }
        guard deck.index == 0 || showsTwoDecks else { return }
        defer { publishNowPlaying() }
        if deck.isAdvancing {
            deck.pendingAdvance = nil
            stopIfIdle()
        } else if deck.isCuePreviewing {
            if let stream = deck.stream { deck.normalPlaybackStart = DDStreamPlayedFrames(stream.pointer) }
            deck.isCuePreviewing = false
            markNowPlaying(deck)
            installBeatGrid(for: deck)
        } else if deck.isPreparing {
            clearStream(on: deck)
            stopIfIdle()
            bufferPausedDeck(deck)
        } else if deck.isPlaying {
            if let stream = deck.stream { DDStreamSetPlaying(stream.pointer, false) }
            markPlayedIfRendered(deck)
            deck.pump?.setRefilling(false)
            deck.isPlaying = false
            deck.isWaitingForBeat = false
            updatePosition(deck)
            if let track = deck.track {
                let snapped = quantizedPosition(deck.position, on: deck, duration: track.duration)
                if snapped != deck.position {
                    clearStream(on: deck)
                    deck.position = snapped
                }
            }
            stopIfIdle()
            bufferPausedDeck(deck)
        } else if let track = deck.track {
            refreshRoute(forPlayback: true)
            guard let outputFormat, route.canPlay else { return }

            if deck.position >= track.duration {
                clearStream(on: deck)
                deck.position = 0
            }
            if !deck.hasManualTempo, let ratio = syncRatio(for: deck) {
                setTempoRatio(ratio, on: deck)
                setFollowing(true, on: deck)
                if let master = syncMaster(for: deck), master.isPlaying, !master.isCuePreviewing, master.beatGrid != nil,
                   let grid = deck.beatGrid {
                    let position = grid.nearestBeat(to: deck.position, duration: track.duration)
                    if position != deck.position {
                        clearStream(on: deck)
                        deck.position = position
                    }
                    prepare(deck, track: track, format: outputFormat, startOnMasterBeat: true)
                    return
                }
            }
            prepare(deck, track: track, format: outputFormat)
        }
    }

    func pressCue(_ deck: Deck) {
        guard !memoOwnsAudio else { return }
        guard deck.index == 0 || showsTwoDecks else { return }
        guard let track = deck.track, let cuePosition = deck.cuePosition, !deck.isCuePreviewing else { return }
        if deck.isPlaying || deck.isPreparing || deck.position >= track.duration {
            returnToCue(deck, position: cuePosition)
        } else if !deck.isAtCue {
            let position = quantizedPosition(deck.position, on: deck, duration: track.duration)
            if position != deck.position { clearStream(on: deck) }
            deck.cuePosition = position
            deck.position = position
            stopIfIdle()
            bufferPausedDeck(deck)
        } else {
            refreshRoute(forPlayback: true)
            guard let outputFormat, route.canPlay else { return }
            if deck.position != cuePosition { clearStream(on: deck) }
            deck.position = cuePosition
            deck.isCuePreviewing = true
            prepare(deck, track: track, format: outputFormat)
        }
    }

    func releaseCue(_ deck: Deck) {
        guard deck.isCuePreviewing, let cuePosition = deck.cuePosition else { return }
        returnToCue(deck, position: cuePosition)
    }

    func enterBackground() {
        foreground = false
        for deck in decks { releaseCue(deck) }
        stopIfIdle()
        publishNowPlaying()
    }

    private func returnToCue(_ deck: Deck, position: Double) {
        clearStream(on: deck)
        deck.position = position
        stopIfIdle()
        bufferPausedDeck(deck)
    }

    func makeMaster(_ deck: Deck) {
        guard deck.originalBPM != nil else { return }
        setFollowing(false, on: deck)
        masterDeckIndex = deck.index
    }

    func canSync(_ deck: Deck) -> Bool {
        deck.isTempoSynced || syncRatio(for: deck) != nil
    }

    func toggleSync(_ deck: Deck) {
        if deck.isTempoSynced {
            setFollowing(false, on: deck)
            setTempoRatio(1, on: deck)
        } else if let ratio = syncRatio(for: deck) {
            deck.hasManualTempo = false
            setTempoRatio(ratio, on: deck)
            setFollowing(true, on: deck)
        }
    }

    func setManualTempo(_ deck: Deck, ratio: Double) {
        guard deck.track != nil, ratio.isFinite else { return }
        let range = tempoRange.bounds
        applyManualTempo(min(max(ratio, range.lowerBound), range.upperBound), on: deck)
    }

    private func applyManualTempo(_ ratio: Double, on deck: Deck) {
        deck.hasManualTempo = true
        setFollowing(false, on: deck)
        setTempoRatio(ratio, on: deck)

        if masterDeckIndex == deck.index {
            for follower in decks where follower.isTempoSynced {
                if let ratio = syncRatio(for: follower) {
                    setTempoRatio(ratio, on: follower)
                } else {
                    setFollowing(false, on: follower)
                }
            }
        }
    }

    func setTappedBPM(_ bpm: Double, on deck: Deck, setsBaseline: Bool) {
        guard deck.track != nil, bpm.isFinite, bpm > 0 else { return }
        if setsBaseline {
            // A track without a detected tempo needs a reference before changing speed.
            deck.tappedOriginalBPM = bpm / deck.tempoRatio
        } else if let original = deck.originalBPM, original > 0 {
            let range = Self.supportedTempoRange
            applyManualTempo(min(max(bpm / original, range.lowerBound), range.upperBound), on: deck)
        }
    }

    private func syncMaster(for deck: Deck) -> Deck? {
        guard let masterDeckIndex, masterDeckIndex != deck.index else { return nil }
        return decks.first { $0.index == masterDeckIndex }
    }

    private func syncRatio(for deck: Deck) -> Double? {
        guard let master = syncMaster(for: deck),
              let targetBPM = master.effectiveBPM, let sourceBPM = deck.originalBPM, sourceBPM > 0
        else { return nil }
        let ratio = targetBPM / sourceBPM
        return Self.supportedTempoRange.contains(ratio) ? ratio : nil
    }

    private func setFollowing(_ enabled: Bool, on deck: Deck) {
        deck.isTempoSynced = enabled
        if !enabled { deck.isWaitingForBeat = false }
        if let stream = deck.stream { DDStreamSetFollowing(stream.pointer, enabled) }
    }

    private func installBeatGrid(for deck: Deck) {
        // Cue previews should neither follow nor provide the master beat phase.
        guard !deck.isCuePreviewing, let grid = deck.beatGrid, let stream = deck.stream, let outputFormat else { return }
        let sampleRate = outputFormat.sampleRate
        DDStreamSetBeatGrid(stream.pointer, (grid.origin - deck.streamStart) * sampleRate, grid.interval * sampleRate)
    }

    private func setTempoRatio(_ ratio: Double, on deck: Deck) {
        deck.tempoRatio = ratio
        if let stream = deck.stream { DDStreamSetRate(stream.pointer, ratio) }
    }

    func jog(_ deck: Deck, by seconds: Double) {
        guard seconds != 0 else { return }
        updatePosition(deck)
        seek(deck, to: deck.position + seconds, quantized: false)
    }

    func quantizedPosition(_ position: Double, on deck: Deck, duration: Double) -> Double {
        guard quantizeEnabled, let grid = deck.beatGrid, position < duration else { return position }
        return grid.nearestBeat(to: position, duration: duration)
    }

    func seek(_ deck: Deck, to seconds: Double, quantized: Bool = true) {
        guard let track = deck.track, seconds.isFinite else { return }
        let resume = !deck.isCuePreviewing && (deck.isPlaying || deck.isPreparing)
        let position = min(max(0, seconds), track.duration)
        let target = quantized ? quantizedPosition(position, on: deck, duration: track.duration) : position
        movePlayhead(on: deck, track: track, to: target, resume: resume, prebuffer: true)
    }

    func scrub(_ deck: Deck, to position: Double, resumesPlayback: Bool, finished: Bool = false) {
        guard let track = deck.track, foreground else { return }
        movePlayhead(on: deck, track: track, to: position, resume: resumesPlayback, prebuffer: finished)
    }

    private func movePlayhead(on deck: Deck, track: LocalTrack, to position: Double, resume: Bool, prebuffer: Bool) {
        guard deck.index == 0 || showsTwoDecks else { return }
        clearStream(on: deck)
        deck.position = position
        if resume, !active, position < track.duration { refreshRoute(forPlayback: true) }
        if resume, let outputFormat, route.canPlay, deck.position < track.duration {
            prepare(deck, track: track, format: outputFormat, resumingSeek: true)
        } else {
            stopIfIdle()
            if prebuffer { bufferPausedDeck(deck) }
        }
    }

    private func observe(_ name: Notification.Name, callback: @escaping @MainActor (Notification) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notification in
            // Session setters can emit notifications as part of reconfiguring the route.
            DispatchQueue.main.async { callback(notification) }
        })
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType) {
        if memoOwnsAudio {
            interrupted = type == .began
            return
        }
        switch type {
        case .began:
            interrupted = true
            active = false
            suspendOutput(recordingReason: "Audio was interrupted.")
            route = .interrupted
        case .ended:
            interrupted = false
            refreshRoute(probe: audioOutput != .iphone, forPlayback: keepsOutputPrimed)
            updateRecordingRoute()
            primeOutput()
        @unknown default: break
        }
    }

    private func refreshRoute(probe: Bool = false, forPlayback: Bool = false) {
        guard !interrupted, !memoOwnsAudio else { return }
        do {
            if !configured {
                try session.setCategory(.playback, mode: .default)
                try session.setSupportsMultichannelContent(true)
                try? session.setPreferredIOBufferDuration(0.005)
                configured = true
            }

            if capture != nil, !validCaptureRoute {
                suspendOutput(recordingReason: "Sidekick USB input changed.")
            }
            let wasActive = active
            // Probe on launch or attach. Loaded decks also prime the route in the foreground.
            if !active, forPlayback || (foreground && probe) {
                try session.setActive(true)
                active = true
            }

            switch audioOutput {
            case .wired:
                guard let port = wiredPort(in: session.currentRoute),
                      active, session.outputNumberOfChannels == 2 else {
                    suspendOutput()
                    route = .waitingForWire
                    return
                }
                configureOutput(port: port, channels: 2, route: .wiredReady)
            case .usb:
                guard let port = sidekickPort else {
                    suspendOutput()
                    route = .waitingForUSB
                    return
                }
                guard session.maximumOutputNumberOfChannels >= 4 else {
                    suspendOutput()
                    route = .stereoOnly
                    return
                }
                if session.outputNumberOfChannels != 4 {
                    suspendOutput()
                    try session.setPreferredOutputNumberOfChannels(4)
                }
                guard let currentPort = sidekickPort, currentPort.uid == port.uid,
                      session.outputNumberOfChannels == 4 else {
                    suspendOutput()
                    route = sidekickPort == nil ? .waitingForUSB : .stereoOnly
                    return
                }
                configureOutput(port: currentPort, channels: 4, route: .ready)
            case .iphone:
                guard active, wasActive || forPlayback else {
                    suspendOutput()
                    deactivateSession()
                    route = .local
                    return
                }
                guard let port = session.currentRoute.outputs.first,
                      session.outputNumberOfChannels > 0 else {
                    suspendOutput()
                    route = .unavailable
                    return
                }
                let count = session.outputNumberOfChannels
                // Match the Sidekick's four-channel format so the shared mix leaves outputs 3–4 silent.
                let channels = sidekickPort != nil && count == 4 ? 4 : min(2, count)
                configureOutput(port: port, channels: UInt32(channels), route: .local)
            }
        } catch {
            suspendOutput()
            route = .unavailable
        }
    }

    private func configureOutput(port: AVAudioSessionPortDescription, channels: UInt32, route newRoute: RouteState) {
        let format = OutputFormat(
            uid: port.uid, sampleRate: session.sampleRate, channels: channels, separatesDecks: newRoute == .ready
        )
        guard format.sampleRate.isFinite, format.sampleRate > 0 else {
            suspendOutput()
            route = .unavailable
            return
        }
        if let outputFormat, format != outputFormat { suspendOutput() }
        outputFormat = format
        route = newRoute
    }

    private var sidekickPort: AVAudioSessionPortDescription? { sidekickPort(in: session.currentRoute) }

    private func wiredPort(in route: AVAudioSessionRouteDescription) -> AVAudioSessionPortDescription? {
        guard route.outputs.count == 1, let port = route.outputs.first,
              sidekickPort(in: route) == nil else { return nil }
        return port.portType == .headphones || port.portType == .usbAudio ? port : nil
    }

    private func sidekickPort(in route: AVAudioSessionRouteDescription) -> AVAudioSessionPortDescription? {
        let outputs = route.outputs
        guard outputs.count == 1, let port = outputs.first, port.portType == .usbAudio else { return nil }
        return Self.isSidekick(port) ? port : nil
    }

    private var sidekickInput: AVAudioSessionPortDescription? {
        session.currentRoute.inputs.first(where: Self.isSidekick)
    }

    static func isSidekick(_ port: AVAudioSessionPortDescription) -> Bool {
        guard port.portType == .usbAudio else { return false }
        let name = port.portName.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return name.contains("ep136") || name.contains("sidekick")
    }

    private var validCaptureRoute: Bool {
        guard let capturePortUID, let sidekickInput, sidekickInput.uid == capturePortUID,
              sidekickPort?.uid == outputFormat?.uid, sidekickPort != nil else { return false }
        return session.inputNumberOfChannels == Int(captureChannelCount) &&
            session.outputNumberOfChannels == 4 && session.sampleRate == outputFormat?.sampleRate
    }

    var canUseMemoAudio: Bool { decksAreIdle && !samplePads.playing && !recorder.busy && !interrupted }

    var memoAudioUnavailableMessage: String {
        if interrupted { return "Sampler audio is interrupted." }
        if !decksAreIdle { return "Pause both decks to use sampler audio." }
        if recorder.busy { return "Stop Sidekick recording to use sampler audio." }
        if samplePads.playing { return "Wait for the pads to finish playing." }
        return "Sampler audio is busy."
    }

    func acquireMemoAudio() -> Bool {
        guard !memoOwnsAudio, canUseMemoAudio else { return false }
        memoOwnsAudio = true
        suspendOutput()
        resetRecordingSession()
        return true
    }

    func releaseMemoAudio() {
        guard memoOwnsAudio else { return }
        memoOwnsAudio = false
        refreshRoute(probe: true, forPlayback: keepsOutputPrimed)
        updateRecordingRoute()
        primeOutput()
        publishNowPlaying()
    }

    private var decksAreIdle: Bool {
        decks.allSatisfy { !$0.isPlaying && !$0.isPreparing && !$0.isAdvancing }
    }

    private func updateRecordingRoute() {
        guard !memoOwnsAudio else { return }
        let eligible = recorder.enabled && recorder.permission == .granted && audioOutput == .usb
        recorder.ready = eligible && capture != nil && running && validCaptureRoute && !interrupted

        if recordingSession, (!eligible || (route != .ready && !interrupted)), decksAreIdle, !samplePads.playing, !recorder.busy {
            destroyOutput()
            resetRecordingSession()
            refreshRoute(probe: true, forPlayback: keepsOutputPrimed)
            primeOutput()
        }

        guard recorder.enabled else { return }
        if recorder.ready {
            recorder.availability = "Ready to record the Sidekick main mix."
        } else if recorder.permission != .granted {
            recorder.availability = recorder.permission == .denied
                ? "Allow microphone access in iOS Settings to record the Sidekick over USB."
                : "Audio input permission is required."
        } else if audioOutput != .usb {
            recorder.availability = "Select USB audio output to record."
        } else if interrupted {
            recorder.availability = "Recording is unavailable during an audio interruption."
        } else if let captureFailure {
            recorder.availability = captureFailure
        } else if route == .ready {
            guard decksAreIdle, !samplePads.playing else {
                recorder.availability = "Pause both decks to prepare USB recording."
                return
            }
            if foreground, !recorder.busy { armRecordingRoute() }
        } else {
            recorder.availability = "Connect the EP–136 in USB Multi mode."
        }
    }

    private func armRecordingRoute() {
        guard let capture = CaptureBuffer() else {
            captureFailure = "Couldn't allocate the USB recording buffer."
            return
        }
        idleOutputTask?.cancel()
        idleOutputTask = nil
        destroyOutput()
        deactivateSession()
        do {
            try session.setCategory(.playAndRecord, mode: .default)
            recordingSession = true
            try session.setSupportsMultichannelContent(true)
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
            active = true
            guard sidekickInput != nil, session.maximumInputNumberOfChannels >= 8 else {
                throw AudioStatusError(operation: "Sidekick USB Multi stereo return", status: kAudioUnitErr_FormatNotSupported)
            }
            if session.inputNumberOfChannels != 8 { try session.setPreferredInputNumberOfChannels(8) }
            refreshRoute(forPlayback: true)
            guard route == .ready, let format = outputFormat, let input = sidekickInput,
                  session.inputNumberOfChannels == 8 else {
                throw AudioStatusError(operation: "Sidekick USB Multi route", status: kAudioUnitErr_FormatNotSupported)
            }
            self.capture = capture
            capturePortUID = input.uid
            captureChannelCount = 8
            try createOutput(format: format)
            if let output { try startOutput(output) }
            recorder.ready = true
            recorder.availability = "Ready to record the Sidekick main mix."
        } catch {
            destroyOutput()
            resetRecordingSession()
            captureFailure = "Sidekick USB recording is unavailable. Check USB Multi mode. \(error.localizedDescription)"
            recorder.availability = captureFailure ?? ""
            refreshRoute(probe: true, forPlayback: keepsOutputPrimed)
            primeOutput()
        }
    }

    private func resetRecordingSession() {
        deactivateSession()
        recordingSession = false
        configured = false
    }

    private func deactivateSession() {
        guard active else { return }
        if (try? session.setActive(false, options: .notifyOthersOnDeactivation)) != nil { active = false }
    }

    private func prepare(
        _ deck: Deck, track: LocalTrack, format: OutputFormat, startOnMasterBeat: Bool = false, resumingSeek: Bool = false
    ) {
        if let bufferedRate = deck.bufferedSampleRate, bufferedRate != format.sampleRate {
            let previewing = deck.isCuePreviewing
            clearStream(on: deck)
            deck.isCuePreviewing = previewing
        }
        idleOutputTask?.cancel()
        idleOutputTask = nil
        deck.isPreparing = true
        deck.isResumingSeek = resumingSeek
        deck.startOnMasterBeat = startOnMasterBeat
        if deck.stream != nil {
            playBufferedStream(on: deck, format: format)
        } else if deck.pendingStart == nil {
            bufferStream(for: deck, track: track, sampleRate: format.sampleRate)
        }
    }

    private func bufferPausedDeck(_ deck: Deck) {
        guard foreground, route.canPlay, !deck.isPlaying, !deck.isPreparing,
              deck.index == 0 || showsTwoDecks,
              let track = deck.track, deck.position < track.duration else { return }
        let sampleRate = outputFormat?.sampleRate ?? session.sampleRate
        guard sampleRate.isFinite, sampleRate > 0 else { return }
        if let bufferedRate = deck.bufferedSampleRate, bufferedRate != sampleRate {
            clearStream(on: deck)
        }
        guard deck.stream == nil, deck.pendingStart == nil else { return }
        bufferStream(for: deck, track: track, sampleRate: sampleRate)
    }

    private func bufferStream(for deck: Deck, track: LocalTrack, sampleRate: Double) {
        guard let stream = PCMStream() else {
            if deck.isPreparing {
                playbackFailed(on: deck, error: AudioStatusError(operation: "Allocate playback buffer", status: kAudio_MemFullError))
            }
            return
        }
        let start = UUID()
        deck.pendingStart = start
        deck.streamStart = deck.position
        deck.bufferedSampleRate = sampleRate
        deck.pump = StreamPump(stream: stream, track: track, sampleRate: sampleRate, position: deck.position) {
            [weak self, weak deck] result in
            Task { @MainActor in
                guard let self, let deck, deck.pendingStart == start else { return }
                if deck.isPreparing {
                    // The route can change while the decoder is filling its buffer.
                    self.refreshRoute()
                    guard deck.pendingStart == start, self.route.canPlay,
                          self.outputFormat?.sampleRate == sampleRate else { return }
                }
                deck.pendingStart = nil
                switch result {
                case .success:
                    deck.stream = stream
                    if deck.isPreparing, let format = self.outputFormat, format.sampleRate == sampleRate {
                        self.playBufferedStream(on: deck, format: format)
                    }
                case .failure(let error):
                    if deck.isPreparing {
                        self.playbackFailed(on: deck, error: error)
                    } else {
                        self.clearStream(on: deck)
                    }
                }
            }
        }
    }

    private func playBufferedStream(on deck: Deck, format: OutputFormat) {
        guard let stream = deck.stream else { return }
        do {
            try createOutput(format: format)
            guard let output else { return }
            DDStreamSetRate(stream.pointer, deck.tempoRatio)
            if deck.isCuePreviewing {
                DDStreamSetBeatGrid(stream.pointer, 0, 0)
            } else {
                installBeatGrid(for: deck)
            }
            DDStreamSetFollowing(stream.pointer, deck.isTempoSynced)
            if deck.startOnMasterBeat, deck.isTempoSynced {
                deck.isWaitingForBeat = true
                DDStreamQueueBeatStart(stream.pointer)
            }
            deck.normalPlaybackStart = DDStreamPlayedFrames(stream.pointer)
            DDStreamSetPlaying(stream.pointer, true)
            deck.pump?.setRefilling(true)
            _ = DDOutputSetStream(output, deck.index, stream.pointer)
            try startOutput(output)
            deck.isPreparing = false
            deck.isPlaying = true
            if !deck.isCuePreviewing { markNowPlaying(deck) }
            deck.isResumingSeek = false
            publishNowPlaying()
        } catch {
            playbackFailed(on: deck, error: error)
        }
    }

    private func createOutput(format: OutputFormat) throws {
        if output == nil {
            var handle: OpaquePointer?
            let status = DDOutputCreate(format.sampleRate, format.channels, format.separatesDecks,
                                        captureChannelCount, capture?.pointer, &handle)
            guard status == noErr, let handle else {
                throw AudioStatusError(operation: "Open audio output", status: status)
            }
            output = handle
            updatePadMix()
            for slot in samplePads.slots.indices {
                _ = DDOutputSetPad(handle, UInt32(slot), samplePads.buffer(at: slot)?.pointer)
            }
        }
    }

    private func restorePadAssignments() {
        guard !loadedPadAssignments else { return }
        loadedPadAssignments = true
        for (slot, assignment) in samplePads.slots.enumerated() {
            guard let filename = assignment.filename else { continue }
            let url = SampleFiles.folder.appendingPathComponent(filename)
            Task { await assignPad(slot, to: url) }
        }
    }

    @discardableResult
    func assignPad(_ slot: Int, to url: URL) async -> String? {
        guard samplePads.slots.indices.contains(slot), !samplePads.slots[slot].loading, SampleFiles.contains(url) else {
            return "This clip is unavailable."
        }
        samplePads.setLoading(true, at: slot)
        defer { samplePads.setLoading(false, at: slot) }
        do {
            let buffer = try await Task.detached(priority: .userInitiated) { try PadBuffer(url: url) }.value
            installPad(buffer, filename: url.lastPathComponent, at: slot)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func clearPad(_ slot: Int) {
        guard samplePads.slots.indices.contains(slot), !samplePads.slots[slot].loading else { return }
        installPad(nil, filename: nil, at: slot)
        stopIfIdle()
    }

    private func installPad(_ buffer: PadBuffer?, filename: String?, at slot: Int) {
        let retired = samplePads.install(buffer, filename: filename, at: slot)
        if let output {
            let epoch = DDOutputSetPad(output, UInt32(slot), buffer?.pointer)
            if let retired, running { retiredPads.append((retired, epoch)) }
        }
    }

    func setPadChannel(_ channel: Int) {
        samplePads.channel = channel
        updatePadMix()
    }

    func setPadLevel(_ level: Double) {
        samplePads.level = level
        updatePadMix()
    }

    private func updatePadMix() {
        if let output { DDOutputSetPadMix(output, UInt32(samplePads.channel), Float(samplePads.level)) }
    }

    func firePad(_ slot: Int) {
        guard !memoOwnsAudio, !interrupted, samplePads.visibleSlots.contains(slot),
              samplePads.buffer(at: slot) != nil else { return }
        if !running {
            refreshRoute(forPlayback: true)
            guard route.canPlay, let outputFormat else {
                issue = Issue(title: "Audio output unavailable", detail: "Connect the selected audio output to fire a pad.")
                return
            }
            do {
                try createOutput(format: outputFormat)
                if let output { try startOutput(output) }
            } catch {
                issue = Issue(title: "Couldn't start pad playback", detail: error.localizedDescription)
                return
            }
        }
        idleOutputTask?.cancel()
        idleOutputTask = nil
        samplePads.trigger(slot)
    }

    func setPadCount(_ count: Int) {
        samplePads.setCount(count)
        stopIfIdle()
    }

    private var keepsOutputPrimed: Bool {
        foreground && visibleDecks.contains { $0.track != nil }
    }

    private func primeOutput() {
        defer { stopIfIdle() }
        guard !memoOwnsAudio, keepsOutputPrimed, active, route.canPlay, let format = outputFormat else { return }
        if !running {
            do {
                try createOutput(format: format)
                if let output { try startOutput(output) }
            } catch {
                suspendOutput()
            }
        }
        for deck in visibleDecks { bufferPausedDeck(deck) }
    }

    private func startOutput(_ output: OpaquePointer) throws {
        guard !running else { return }
        let status = DDOutputStart(output)
        guard status == noErr else {
            suspendOutput()
            throw AudioStatusError(operation: "Start audio playback", status: status)
        }
        running = true
    }

    private func clearStream(on deck: Deck) {
        markPlayedIfRendered(deck)
        deck.pendingStart = nil
        deck.pendingAdvance = nil
        deck.bufferedSampleRate = nil
        deck.startOnMasterBeat = false
        deck.isPreparing = false
        deck.isResumingSeek = false
        deck.isPlaying = false
        deck.isWaitingForBeat = false
        deck.isCuePreviewing = false
        deck.pump?.cancel()
        deck.pump = nil
        if let stream = deck.stream, let output {
            DDStreamSetPlaying(stream.pointer, false)
            let epoch = DDOutputSetStream(output, deck.index, nil)
            if running { retired.append((stream, epoch)) }
        }
        deck.stream = nil
    }

    private func destroyOutput() {
        if let output { DDOutputDestroy(output) }
        samplePads.stop()
        retiredPads.removeAll()
        output = nil
        capture = nil
        capturePortUID = nil
        captureChannelCount = 0
        recorder.ready = false
        running = false
        retired.removeAll()
    }

    private func suspendOutput(recordingReason: String = "The audio route changed.") {
        recorder.stop(reason: recordingReason)
        idleOutputTask?.cancel()
        idleOutputTask = nil
        destroyOutput()
        for deck in decks { pauseTransport(on: deck) }
        outputFormat = nil
        publishNowPlaying()
    }

    private func pauseTransport(on deck: Deck) {
        if let stream = deck.stream { DDStreamSetPlaying(stream.pointer, false) }
        if deck.isCuePreviewing, let cuePosition = deck.cuePosition {
            deck.position = cuePosition
        } else {
            updatePosition(deck)
        }
        clearStream(on: deck)
    }

    private func stopIfIdle() {
        guard !samplePads.playing, !recorder.busy, !(foreground && recorder.ready), active || output != nil, decksAreIdle else { return }
        if keepsOutputPrimed {
            // Keep quick Cue and Play restarts warm, then release the silent audio route.
            guard idleOutputTask == nil else { return }
            idleOutputTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch { return }
                guard let self, !Task.isCancelled else { return }
                idleOutputTask = nil
                guard !samplePads.playing, !recorder.busy, !(foreground && recorder.ready), decksAreIdle else { return }
                releaseIdleOutput()
            }
        } else {
            idleOutputTask?.cancel()
            idleOutputTask = nil
            releaseIdleOutput()
        }
    }

    private func releaseIdleOutput() {
        // Decoded buffers remain ready even when RemoteIO and the audio session are idle.
        destroyOutput()
        deactivateSession()
    }

    private func updatePosition(_ deck: Deck) {
        guard let stream = deck.stream, let outputFormat, let track = deck.track else { return }
        let rendered = Double(DDStreamPlayedFrames(stream.pointer)) / outputFormat.sampleRate
        let position = min(track.duration, deck.streamStart + rendered)
        if deck.position != position { deck.position = position }
    }

    private func markPlayedIfRendered(_ deck: Deck) {
        guard deck.isPlaying, !deck.isCuePreviewing, let id = deck.libraryTrackID,
              !playedTracks.contains(id), let stream = deck.stream,
              DDStreamPlayedFrames(stream.pointer) > deck.normalPlaybackStart else { return }
        playedTracks.insert(id)
    }

    private func tick() {
        if let output {
            let epoch = DDOutputRenderEpoch(output)
            retired.removeAll { $0.epoch < epoch }
            retiredPads.removeAll { $0.epoch < epoch }
        }
        if samplePads.playing {
            samplePads.updatePlaying()
            if !samplePads.playing { stopIfIdle() }
        }
        for deck in decks {
            guard deck.isPlaying, let stream = deck.stream else { continue }
            if deck.isWaitingForBeat, !DDStreamIsWaitingForBeat(stream.pointer) {
                deck.isWaitingForBeat = false
            }
            updatePosition(deck)
            markPlayedIfRendered(deck)
            var status: OSStatus = noErr
            if DDStreamDrained(stream.pointer, &status) {
                if status == noErr {
                    if deck.isCuePreviewing {
                        releaseCue(deck)
                    } else {
                        if let track = deck.track { deck.position = track.duration }
                        clearStream(on: deck)
                        advanceAfterEnd(on: deck)
                        stopIfIdle()
                    }
                } else {
                    playbackFailed(on: deck, error: AudioStatusError(operation: "Decode track", status: status))
                }
            }
        }
        recorder.checkCapture()
        if foreground, decksAreIdle, !samplePads.playing, !recorder.busy,
           (recordingSession && !recorder.enabled ||
            recorder.enabled && !recorder.ready && recorder.permission == .granted && route == .ready && captureFailure == nil) {
            updateRecordingRoute()
        }
        publishNowPlaying()
    }

    private var nowPlayingDeck: Deck? {
        let eligible = visibleDecks.filter { $0.nowPlayingOrder > 0 && !$0.isCuePreviewing }
        let playing = eligible.filter { nowPlayingRate(for: $0) > 0 }
        if let latest = playing.max(by: { $0.nowPlayingOrder < $1.nowPlayingOrder }) { return latest }
        if let previous = nowPlayingSnapshot?.track, let deck = eligible.first(where: { $0.track == previous }) {
            return deck
        }
        return eligible.max { $0.nowPlayingOrder < $1.nowPlayingOrder }
    }

    private func nowPlayingRate(for deck: Deck) -> Double {
        deck.isPlaying && !deck.isWaitingForBeat ? deck.tempoRatio : 0
    }

    private func markNowPlaying(_ deck: Deck) {
        // A seek resumes the same performance without changing deck priority.
        guard !deck.isResumingSeek || deck.nowPlayingOrder == 0 else { return }
        playbackOrder += 1
        deck.nowPlayingOrder = playbackOrder
    }

    private func publishNowPlaying() {
        let selectedDeck = nowPlayingDeck
        setMediaCommandsEnabled(!memoOwnsAudio && route.canPlay && selectedDeck != nil)
        guard !memoOwnsAudio else { return }
        guard let deck = selectedDeck, let track = deck.track else {
            if nowPlayingSnapshot != nil {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                nowPlayingSnapshot = nil
            }
            return
        }

        let rate = nowPlayingRate(for: deck)
        let now = ProcessInfo.processInfo.systemUptime
        let position = deck.position
        let trackChanged = nowPlayingSnapshot?.track != track
        if let previous = nowPlayingSnapshot, !trackChanged, previous.rate == rate {
            let projected = min(track.duration, previous.position + (now - previous.uptime) * rate)
            let tolerance = rate == 0 ? 0.001 : 0.35
            if abs(projected - position) < tolerance { return }
        }

        let center = MPNowPlayingInfoCenter.default()
        var info = trackChanged ? [:] : center.nowPlayingInfo ?? [:]
        if info.isEmpty {
            info[MPMediaItemPropertyTitle] = deck.metadata?.title ??
                (SampleFiles.contains(track.url) ? track.name : track.url.deletingPathExtension().lastPathComponent)
            info[MPMediaItemPropertyArtist] = deck.metadata?.artist
            info[MPMediaItemPropertyPlaybackDuration] = track.duration
            info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
            if #available(iOS 18.0, *) {
                info[MPNowPlayingInfoPropertyExcludeFromSuggestions] = true
            }
            if let artwork = deck.metadata?.artwork {
                let image = UIImage(cgImage: artwork)
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            }
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        center.nowPlayingInfo = info
        nowPlayingSnapshot = NowPlayingSnapshot(track: track, position: position, rate: rate, uptime: now)
    }

    private func registerMediaCommands() {
        let commands = MPRemoteCommandCenter.shared()
        commands.previousTrackCommand.isEnabled = false
        commands.nextTrackCommand.isEnabled = false

        for command in [commands.playCommand, commands.pauseCommand, commands.togglePlayPauseCommand] {
            let target = command.addTarget { [weak self, weak command] _ in
                DispatchQueue.main.async {
                    guard let self, let command, self.route.canPlay, let deck = self.nowPlayingDeck else { return }
                    let running = deck.isPlaying || deck.isPreparing || deck.isAdvancing
                    if command === commands.togglePlayPauseCommand || running == (command === commands.pauseCommand) {
                        self.toggle(deck)
                    }
                }
                return .success
            }
            mediaCommandTargets.append((command, target))
        }

        let seekCommand = commands.changePlaybackPositionCommand
        let target = seekCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            DispatchQueue.main.async {
                guard let self, !self.memoOwnsAudio, self.route.canPlay, let deck = self.nowPlayingDeck else { return }
                self.seek(deck, to: position, quantized: false)
                self.publishNowPlaying()
            }
            return .success
        }
        mediaCommandTargets.append((seekCommand, target))
        setMediaCommandsEnabled(false)
    }

    private func setMediaCommandsEnabled(_ enabled: Bool) {
        for (command, _) in mediaCommandTargets where command.isEnabled != enabled { command.isEnabled = enabled }
    }

    private func advanceAfterEnd(on deck: Deck) {
        guard playbackMode == .continuous, !deck.isImporting, let library = deck.library,
              let id = deck.libraryTrackID else { return }
        let remaining = library.tracksFollowing(id)
        guard !remaining.isEmpty else { return }

        let token = UUID()
        deck.pendingAdvance = token
        deck.isImporting = true
        Task { [weak self] in
            guard let self else { return }
            defer {
                if deck.pendingAdvance == token { deck.pendingAdvance = nil }
                deck.isImporting = false
                stopIfIdle()
            }
            for nextID in remaining {
                guard deck.pendingAdvance == token else { return }
                guard let selected = try? await library.load(nextID) else { continue }
                guard deck.pendingAdvance == token else { return }
                let cue = await initialCue(for: selected.track)
                guard deck.pendingAdvance == token, route.canPlay, deck.index == 0 || showsTwoDecks else { return }
                install(selected, cue: cue, from: library, on: deck)
                toggle(deck)
                return
            }
        }
    }

    private func playbackFailed(on deck: Deck, error: Error) {
        if deck.isCuePreviewing {
            releaseCue(deck)
        } else {
            updatePosition(deck)
            clearStream(on: deck)
            stopIfIdle()
        }
        issue = Issue(title: "Deck \(deck.number) couldn't play", detail: error.localizedDescription)
    }
}
