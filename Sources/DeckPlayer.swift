import AVFoundation
import Foundation
import Observation

@MainActor @Observable
final class DeckPlayer {
    static let manualTempoRange = 0.92 ... 1.08

    @MainActor @Observable
    final class Deck {
        let index: UInt32
        var track: LocalTrack?
        var metadata: TrackMetadata?
        var waveform: [Float] = []
        var bpm: Int?
        var beatGrid: BeatGrid?
        var isQuantized = false
        fileprivate(set) var tempoRatio = 1.0
        fileprivate(set) var isTempoSynced = false
        var isAnalyzingTempo = false
        var position: Double = 0
        var isPlaying = false
        var isPreparing = false
        var isWaitingForBeat = false
        var isImporting = false
        fileprivate(set) var cuePosition: Double?
        fileprivate(set) var isCuePreviewing = false

        @ObservationIgnored fileprivate var metadataLoad: Task<Void, Never>?
        @ObservationIgnored fileprivate var waveformLoad: Task<Void, Never>?
        @ObservationIgnored fileprivate var tempoAnalysis: Task<Void, Never>?
        @ObservationIgnored fileprivate var pump: StreamPump?
        @ObservationIgnored fileprivate var stream: PCMStream?
        @ObservationIgnored fileprivate var streamStart: Double = 0
        @ObservationIgnored fileprivate var pendingStart: UUID?
        @ObservationIgnored fileprivate var bufferedSampleRate: Double?
        @ObservationIgnored fileprivate var startOnMasterBeat = false
        @ObservationIgnored fileprivate var hasManualTempo = false

        init(index: UInt32) { self.index = index }

        var originalBPM: Double? {
            if let beatGrid { return 60 / beatGrid.interval }
            return bpm.map(Double.init)
        }

        var effectiveBPM: Double? { originalBPM.map { $0 * tempoRatio } }

        var isAtCue: Bool {
            guard let cuePosition, !isPlaying, !isPreparing else { return false }
            return abs(position - cuePosition) < 0.001
        }

        func seekPosition(to seconds: Double, duration: Double) -> Double {
            guard isQuantized, let beatGrid, seconds < duration else { return seconds }
            return beatGrid.nearestBeat(to: seconds, duration: duration)
        }

        var number: Int { Int(index) + 1 }
        var usbPair: String { index == 0 ? "1–2" : "3–4" }
    }

    enum RouteState: Equatable {
        case local, stereoOnly, ready, interrupted, unavailable

        var canPlay: Bool { self == .local || self == .ready }

        var label: String {
            switch self {
            case .local: "Connect via USB-C"
            case .stereoOnly: "Set USB to Multi"
            case .ready: "Connected"
            case .interrupted: "Audio paused"
            case .unavailable: "Audio unavailable"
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
    }

    let decks = [Deck(index: 0), Deck(index: 1)]
    private(set) var masterDeckIndex: UInt32?
    var route: RouteState = .local
    var issue: Issue?

    @ObservationIgnored private let session = AVAudioSession.sharedInstance()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var outputFormat: OutputFormat?
    @ObservationIgnored private var output: OpaquePointer?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var idleOutputTask: Task<Void, Never>?
    @ObservationIgnored private var retired: [(stream: PCMStream, epoch: UInt64)] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var importDirectory: URL?

    deinit {
        idleOutputTask?.cancel()
        ticker?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let output { DDOutputDestroy(output) }
    }

    func start() {
        foreground = true
        if observers.isEmpty {
            observe(AVAudioSession.routeChangeNotification) { [weak self] notification in
                guard let self else { return }
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let attached = reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
                let detached = reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                guard active || (foreground && (attached || detached)) else { return }
                if detached,
                   let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription,
                   sidekickPort(in: previous) != nil {
                    suspendOutput()
                }
                refreshRoute(probe: attached || detached)
                primeOutput()
            }
            observe(AVAudioSession.interruptionNotification) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let interruption = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                self?.handleInterruption(interruption)
            }
            observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
                guard let self else { return }
                suspendOutput()
                active = false
                configured = false
                interrupted = false
                refreshRoute(forPlayback: keepsOutputPrimed)
                primeOutput()
            }
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        }
        refreshRoute(probe: true, forPlayback: keepsOutputPrimed)
        primeOutput()
    }

    func importTrack(from url: URL, on deck: Deck) {
        guard !deck.isImporting else { return }
        do {
            let directory = try trackDirectory()
            deck.isImporting = true
            Task { [weak self, weak deck] in
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try LocalTrack.importFile(url, into: directory) }
                }.value
                guard let self, let deck else { return }
                deck.isImporting = false
                switch result {
                case .success(let track):
                    let replaced = deck.track
                    clearStream(on: deck)
                    if masterDeckIndex == deck.index {
                        for follower in decks where follower.index != deck.index {
                            setFollowing(false, on: follower)
                        }
                    }
                    setFollowing(false, on: deck)
                    deck.hasManualTempo = false
                    setTempoRatio(1, on: deck)
                    deck.track = track
                    deck.metadata = nil
                    deck.metadataLoad?.cancel()
                    deck.metadataLoad = Task.detached(priority: .utility) { [weak deck] in
                        let metadata = await track.readMetadata()
                        guard !Task.isCancelled else { return }
                        await MainActor.run { [weak deck] in
                            guard let deck, deck.track == track else { return }
                            deck.metadata = metadata
                            deck.metadataLoad = nil
                        }
                    }
                    deck.position = 0
                    deck.cuePosition = 0
                    deck.waveform = []
                    deck.tempoAnalysis?.cancel()
                    deck.bpm = nil
                    deck.beatGrid = nil
                    deck.isQuantized = false
                    deck.isAnalyzingTempo = true
                    deck.tempoAnalysis = Task.detached(priority: .utility) { [weak self, weak deck] in
                        let tempo = try? track.analyzeTempo()
                        guard !Task.isCancelled else { return }
                        await MainActor.run { [weak self, weak deck] in
                            guard let self, let deck, deck.track == track else { return }
                            deck.bpm = tempo?.bpm
                            deck.beatGrid = tempo?.beatGrid
                            deck.isQuantized = deck.beatGrid != nil
                            self.installBeatGrid(for: deck)
                            deck.isAnalyzingTempo = false
                            deck.tempoAnalysis = nil
                        }
                    }
                    if !active, keepsOutputPrimed { refreshRoute(forPlayback: true) }
                    primeOutput()
                    if let replaced { try? FileManager.default.removeItem(at: replaced.url) }
                    deck.waveformLoad?.cancel()
                    deck.waveformLoad = Task.detached(priority: .utility) { [weak deck] in
                        let peaks = try? track.waveform()
                        guard !Task.isCancelled else { return }
                        await MainActor.run { [weak deck] in
                            guard let deck, deck.track == track else { return }
                            deck.waveform = peaks ?? []
                            deck.waveformLoad = nil
                        }
                    }
                case .failure(let error):
                    issue = Issue(title: "Couldn't load track", detail: error.localizedDescription)
                }
            }
        } catch {
            issue = Issue(title: "Couldn't load track", detail: error.localizedDescription)
        }
    }

    func toggle(_ deck: Deck) {
        if deck.isCuePreviewing {
            deck.isCuePreviewing = false
            installBeatGrid(for: deck)
        } else if deck.isPreparing {
            clearStream(on: deck)
            stopIfIdle()
            bufferPausedDeck(deck)
        } else if deck.isPlaying {
            if let stream = deck.stream { DDStreamSetPlaying(stream.pointer, false) }
            deck.pump?.setRefilling(false)
            deck.isPlaying = false
            deck.isWaitingForBeat = false
            updatePosition(deck)
            if deck.isQuantized, let grid = deck.beatGrid, let track = deck.track {
                let snapped = grid.nearestBeat(to: deck.position, duration: track.duration)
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
        guard let track = deck.track, let cuePosition = deck.cuePosition, !deck.isCuePreviewing else { return }
        if deck.isPlaying || deck.isPreparing || deck.position >= track.duration {
            returnToCue(deck, position: cuePosition)
        } else if !deck.isAtCue {
            let position = deck.seekPosition(to: deck.position, duration: track.duration)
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
    }

    private func returnToCue(_ deck: Deck, position: Double) {
        clearStream(on: deck)
        deck.position = position
        stopIfIdle()
        bufferPausedDeck(deck)
    }

    func makeMaster(_ deck: Deck) {
        guard deck.bpm != nil else { return }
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
        let range = Self.manualTempoRange
        deck.hasManualTempo = true
        setFollowing(false, on: deck)
        setTempoRatio(min(max(ratio, range.lowerBound), range.upperBound), on: deck)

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

    private func syncMaster(for deck: Deck) -> Deck? {
        guard let masterDeckIndex, masterDeckIndex != deck.index else { return nil }
        return decks.first { $0.index == masterDeckIndex }
    }

    private func syncRatio(for deck: Deck) -> Double? {
        guard let master = syncMaster(for: deck),
              let targetBPM = master.effectiveBPM, let sourceBPM = deck.originalBPM, sourceBPM > 0
        else { return nil }
        let ratio = targetBPM / sourceBPM
        return (0.25 ... 4).contains(ratio) ? ratio : nil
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

    func seek(_ deck: Deck, to seconds: Double, quantized: Bool = true) {
        guard let track = deck.track, seconds.isFinite else { return }
        let resume = !deck.isCuePreviewing && (deck.isPlaying || deck.isPreparing)
        let position = min(max(0, seconds), track.duration)
        let target = quantized ? deck.seekPosition(to: position, duration: track.duration) : position
        movePlayhead(on: deck, track: track, to: target, resume: resume, prebuffer: true)
    }

    func scrub(_ deck: Deck, to position: Double, resumesPlayback: Bool, finished: Bool = false) {
        guard let track = deck.track, foreground else { return }
        movePlayhead(on: deck, track: track, to: position, resume: resumesPlayback, prebuffer: finished)
    }

    private func movePlayhead(on deck: Deck, track: LocalTrack, to position: Double, resume: Bool, prebuffer: Bool) {
        clearStream(on: deck)
        deck.position = position
        if resume, !active, position < track.duration { refreshRoute(forPlayback: true) }
        if resume, let outputFormat, route.canPlay, deck.position < track.duration {
            prepare(deck, track: track, format: outputFormat)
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

    private func trackDirectory() throws -> URL {
        if let importDirectory { return importDirectory }
        let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = cache.appendingPathComponent("DualDeckTracks", isDirectory: true)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        importDirectory = directory
        return directory
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType) {
        switch type {
        case .began:
            interrupted = true
            active = false
            suspendOutput()
            route = .interrupted
        case .ended:
            interrupted = false
            refreshRoute(forPlayback: keepsOutputPrimed)
            primeOutput()
        @unknown default: break
        }
    }

    private func refreshRoute(probe: Bool = false, forPlayback: Bool = false) {
        guard !interrupted else { return }
        do {
            if !configured {
                try session.setCategory(.playback, mode: .default)
                try session.setSupportsMultichannelContent(true)
                try? session.setPreferredIOBufferDuration(0.005)
                configured = true
            }

            let wasActive = active
            // Probe on launch or attach. Loaded decks also prime the route in the foreground.
            if !active, forPlayback || (foreground && probe) {
                try session.setActive(true)
                active = true
            }

            if let port = sidekickPort {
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
                    route = sidekickPort == nil ? .local : .stereoOnly
                    return
                }
                configureOutput(port: currentPort, channels: 4, route: .ready)
            } else if active, wasActive || forPlayback {
                guard let port = session.currentRoute.outputs.first,
                      session.outputNumberOfChannels > 0 else {
                    suspendOutput()
                    route = .unavailable
                    return
                }
                configureOutput(port: port, channels: UInt32(min(2, session.outputNumberOfChannels)), route: .local)
            } else {
                suspendOutput()
                deactivateSession()
                route = .local
            }
        } catch {
            suspendOutput()
            route = .unavailable
        }
    }

    private func configureOutput(port: AVAudioSessionPortDescription, channels: UInt32, route newRoute: RouteState) {
        let format = OutputFormat(uid: port.uid, sampleRate: session.sampleRate, channels: channels)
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

    private func sidekickPort(in route: AVAudioSessionRouteDescription) -> AVAudioSessionPortDescription? {
        let outputs = route.outputs
        guard outputs.count == 1, let port = outputs.first, port.portType == .usbAudio else { return nil }
        let name = port.portName.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return name.contains("ep136") || name.contains("sidekick") ? port : nil
    }

    private func deactivateSession() {
        guard active else { return }
        if (try? session.setActive(false, options: .notifyOthersOnDeactivation)) != nil { active = false }
    }

    private func prepare(_ deck: Deck, track: LocalTrack, format: OutputFormat, startOnMasterBeat: Bool = false) {
        if let bufferedRate = deck.bufferedSampleRate, bufferedRate != format.sampleRate {
            let previewing = deck.isCuePreviewing
            clearStream(on: deck)
            deck.isCuePreviewing = previewing
        }
        idleOutputTask?.cancel()
        idleOutputTask = nil
        deck.isPreparing = true
        deck.startOnMasterBeat = startOnMasterBeat
        if deck.stream != nil {
            playBufferedStream(on: deck, format: format)
        } else if deck.pendingStart == nil {
            bufferStream(for: deck, track: track, sampleRate: format.sampleRate)
        }
    }

    private func bufferPausedDeck(_ deck: Deck) {
        guard foreground, route.canPlay, !deck.isPlaying, !deck.isPreparing,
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
            DDStreamSetPlaying(stream.pointer, true)
            deck.pump?.setRefilling(true)
            _ = DDOutputSetStream(output, deck.index, stream.pointer)
            try startOutput(output)
            deck.isPreparing = false
            deck.isPlaying = true
        } catch {
            playbackFailed(on: deck, error: error)
        }
    }

    private func createOutput(format: OutputFormat) throws {
        if output == nil {
            var handle: OpaquePointer?
            let status = DDOutputCreate(format.sampleRate, format.channels, &handle)
            guard status == noErr, let handle else {
                throw AudioStatusError(operation: "Open audio output", status: status)
            }
            output = handle
        }
    }

    private var keepsOutputPrimed: Bool {
        foreground && decks.contains { $0.track != nil }
    }

    private func primeOutput() {
        defer { stopIfIdle() }
        guard keepsOutputPrimed, active, route.canPlay, let format = outputFormat else { return }
        if !running {
            do {
                try createOutput(format: format)
                if let output { try startOutput(output) }
            } catch {
                suspendOutput()
            }
        }
        for deck in decks { bufferPausedDeck(deck) }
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
        deck.pendingStart = nil
        deck.bufferedSampleRate = nil
        deck.startOnMasterBeat = false
        deck.isPreparing = false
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
        output = nil
        running = false
        retired.removeAll()
    }

    private func suspendOutput() {
        idleOutputTask?.cancel()
        idleOutputTask = nil
        destroyOutput()
        for deck in decks {
            if deck.isCuePreviewing, let cuePosition = deck.cuePosition {
                deck.position = cuePosition
            } else {
                updatePosition(deck)
            }
            clearStream(on: deck)
        }
        outputFormat = nil
    }

    private func stopIfIdle() {
        guard active || output != nil, decks.allSatisfy({ !$0.isPlaying && !$0.isPreparing }) else { return }
        if keepsOutputPrimed {
            // Keep quick Cue and Play restarts warm, then release the silent audio route.
            guard idleOutputTask == nil else { return }
            idleOutputTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch { return }
                guard let self, !Task.isCancelled else { return }
                idleOutputTask = nil
                guard decks.allSatisfy({ !$0.isPlaying && !$0.isPreparing }) else { return }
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

    private func tick() {
        if let output {
            let epoch = DDOutputRenderEpoch(output)
            retired.removeAll { $0.epoch < epoch }
        }
        for deck in decks {
            guard deck.isPlaying, let stream = deck.stream else { continue }
            if deck.isWaitingForBeat, !DDStreamIsWaitingForBeat(stream.pointer) {
                deck.isWaitingForBeat = false
            }
            updatePosition(deck)
            var status: OSStatus = noErr
            if DDStreamDrained(stream.pointer, &status) {
                if status == noErr {
                    if deck.isCuePreviewing {
                        releaseCue(deck)
                    } else {
                        if let track = deck.track { deck.position = track.duration }
                        clearStream(on: deck)
                        stopIfIdle()
                    }
                } else {
                    playbackFailed(on: deck, error: AudioStatusError(operation: "Decode track", status: status))
                }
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
