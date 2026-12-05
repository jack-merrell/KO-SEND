import AVFoundation
import Observation
import UIKit

@MainActor @Observable
final class MemoRecorder {
    enum Source: String, CaseIterable {
        case usb = "USB Input"
        case iphone = "iPhone Mic"

        var portType: AVAudioSession.Port { self == .usb ? .usbAudio : .builtInMic }
    }

    enum State { case idle, starting, armed, recording, paused, saving }

    private(set) var source: Source = .iphone
    private(set) var autoStart = false
    private(set) var waitingLevel = 0.0
    private(set) var isReplacing = false
    private(set) var state: State = .idle
    private(set) var takes: [MemoTake] = []
    private(set) var selectedID: UUID?
    private(set) var livePeaks: [Float] = []
    private(set) var draft: MemoDraft?
    private(set) var preparingPlayback = false
    private(set) var exportingSample = false
    private(set) var capturedDuration: Double = 0
    private(set) var clipped = false
    private(set) var position: Double = 0
    private(set) var playing = false
    private(set) var inputName: String?
    private(set) var inputUnavailable = false
    private(set) var permission = AVAudioApplication.shared.recordPermission
    var message: String?

    @ObservationIgnored private let session = AVAudioSession.sharedInstance()
    @ObservationIgnored private let store = MemoStore()
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var capture: CaptureBuffer?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var sampleExport: Task<URL, Error>?
    @ObservationIgnored private var previewPlayer: AVPlayer?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewEnd: Double?
    @ObservationIgnored private var savedAudition = false
    @ObservationIgnored private var previewStartTime: ContinuousClock.Instant?
    @ObservationIgnored private var inputUID: String?
    @ObservationIgnored private var takeFormat: AVAudioFormat?
    @ObservationIgnored private var discard = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    var selected: MemoTake? { takes.first { $0.id == selectedID } }
    var hasDraft: Bool { state == .armed || state == .recording || state == .paused }
    var canBrowse: Bool { state == .idle && !exportingSample }

    func prepare() async {
        refreshInput()
        guard !loaded, state == .idle, !playing, !preparingPlayback else { return }
        loaded = true
        defer { loaded = false }
        do {
            let refreshed = try await Task.detached(priority: .utility) { [store] in try store.takes() }.value
            guard state == .idle, !playing, !preparingPlayback else { return }
            takes = refreshed
            if selected == nil {
                selectedID = refreshed.first?.id
                position = 0
            }
        } catch {
            message = error.localizedDescription
        }
    }

    func setSource(_ source: Source) {
        guard state == .idle else { return }
        self.source = source
        inputUnavailable = false
        message = nil
        refreshInput()
    }

    func toggleAutoStart() {
        guard state == .idle, source == .usb else { return }
        autoStart.toggle()
    }

    func startNow() {
        guard state == .armed, let capture else { return }
        DDCaptureStartWithoutSignal(capture.pointer)
        state = .recording
    }

    func pollWaitingLevel() {
        guard state == .armed, let capture else { return }
        let peak = Double(DDCaptureInputPeak(capture.pointer))
        let scaled = min(1, max(0, (20 * log10(max(peak, 0.00001)) + 60) / 60))
        waitingLevel = max(scaled, waitingLevel * 0.7)
    }

    func refreshInput() {
        permission = AVAudioApplication.shared.recordPermission
        if let port = matchingInput {
            inputUnavailable = false
            inputName = inputLabel(for: port)
        } else if source == .iphone {
            inputName = nil
        } else {
            // Some playback categories omit availableInputs. A USB output establishes presence only.
            let usbOutput = session.currentRoute.outputs.first { $0.portType == .usbAudio }
            inputName = usbOutput.map(inputLabel(for:))
        }
    }

    private var matchingInput: AVAudioSessionPortDescription? {
        let inputs = session.availableInputs ?? session.currentRoute.inputs
        let currentUID = session.currentRoute.inputs.first?.uid
        return inputs.first { $0.portType == source.portType && $0.uid == currentUID }
            ?? inputs.first { $0.portType == source.portType }
    }

    private func inputLabel(for port: AVAudioSessionPortDescription) -> String {
        DeckPlayer.isSidekick(port) ? "Sidekick AUX" : port.portName
    }

    private func waitForInput(_ uid: String, channels: Int? = nil) async -> Bool {
        for attempt in 0 ... 12 {
            if session.currentRoute.inputs.first?.uid == uid,
               channels.map({ session.inputNumberOfChannels == $0 }) ?? true {
                return true
            }
            if attempt < 12 { try? await Task.sleep(for: .milliseconds(50)) }
        }
        return false
    }

    func start(on deck: DeckPlayer) async {
        guard state == .idle, !exportingSample, deck.canUseMemoAudio, !inputUnavailable else { return }
        stopPlayback(on: deck)
        state = .starting
        message = nil
        if AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
        }
        refreshInput()
        guard permission == .granted, deck.acquireMemoAudio() else {
            message = permission == .granted ? deck.memoAudioUnavailableMessage : nil
            state = .idle
            return
        }

        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
            try session.setActive(true)
            guard let port = matchingInput else {
                if source == .usb, session.currentRoute.outputs.contains(where: DeckPlayer.isSidekick) {
                    throw MemoError.sidekickAuxUnavailable
                }
                throw MemoError.unavailable
            }
            try session.setPreferredInput(port)
            guard await waitForInput(port.uid) else { throw MemoError.inputChanged }
            let isSidekickAux = DeckPlayer.isSidekick(port)
            if isSidekickAux, session.maximumInputNumberOfChannels < 8 {
                throw MemoError.sidekickAuxUnavailable
            }
            let preferredChannels = isSidekickAux ? 8 : (source == .usb ? min(2, session.maximumInputNumberOfChannels) : 1)
            if preferredChannels > 0, session.inputNumberOfChannels != preferredChannels {
                do {
                    try session.setPreferredInputNumberOfChannels(preferredChannels)
                } catch {
                    if isSidekickAux { throw MemoError.sidekickAuxUnavailable }
                    throw error
                }
            }
            guard await waitForInput(port.uid, channels: isSidekickAux ? 8 : nil) else {
                throw isSidekickAux ? MemoError.sidekickAuxUnavailable : MemoError.inputChanged
            }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            if isSidekickAux, format.channelCount != 8 { throw MemoError.sidekickAuxUnavailable }
            let recordedChannels = isSidekickAux ? UInt32(2) : format.channelCount
            // The eight-channel Sidekick USB return carries AUX on channels 7 and 8.
            let leftIndex = isSidekickAux ? 6 : 0
            guard (1 ... 2).contains(recordedChannels), format.sampleRate.isFinite, format.sampleRate > 0,
                  format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
                  let capture = CaptureBuffer() else { throw MemoError.invalidFormat }
            let id = UUID()
            let fileFormat = deck.recorder.format
            let stage = try store.makeStage(id: id, format: fileFormat)
            let date = Date()
            let secondChannel = recordedChannels == 2
            DDCaptureStart(capture.pointer)
            let armed = source == .usb && autoStart
            if armed { DDCaptureArmSignal(capture.pointer, UInt32(format.sampleRate * 0.015)) }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                guard buffer.format.channelCount == format.channelCount, buffer.format.sampleRate == format.sampleRate,
                      let channels = buffer.floatChannelData else { return }
                DDCapturePush(capture.pointer, channels[leftIndex],
                              secondChannel ? channels[leftIndex + 1] : nil, buffer.frameLength)
            }
            self.engine = engine
            self.capture = capture
            takeFormat = format
            inputUID = port.uid
            inputName = inputLabel(for: port)
            try engine.start()
            selectedID = nil
            livePeaks = []
            draft = nil
            position = 0
            capturedDuration = 0
            clipped = false
            waitingLevel = 0
            discard = false
            isReplacing = false
            state = armed ? .armed : .recording

            let sampleRate = format.sampleRate
            let update: @Sendable (MemoCaptureProgress) async -> Void = { [weak self] progress in
                await self?.show(progress)
            }
            let checkpoint: @Sendable (MemoDraft, UInt64, UInt64?) async -> Void = { [weak self] draft, revision, frame in
                await self?.showDraft(draft, revision: revision, frame: frame)
            }
            job = Task {
                let result = await Task.detached(priority: .utility) { [store] in
                    await MemoCapture.write(capture, stage: stage, store: store, sampleRate: sampleRate,
                                            channels: recordedChannels, format: fileFormat, progress: update, checkpoint: checkpoint)
                }.value
                await complete(result, stage: stage, id: id, date: date, format: fileFormat, on: deck)
            }
        } catch {
            stopEngine()
            releaseAudio(on: deck)
            state = .idle
            if let error = error as? MemoError, error == .unavailable { inputUnavailable = true }
            message = error.localizedDescription
        }
    }

    func togglePause() {
        switch state {
        case .recording:
            guard let capture else { return }
            draft = nil
            DDCaptureSetPaused(capture.pointer, true)
            state = .paused
        case .paused:
            resume(at: nil)
        default:
            break
        }
    }

    func replaceFromPlayhead() { resume(at: position) }

    private func resume(at time: Double?) {
        guard state == .paused, !exportingSample, let capture, let draft else { return }
        stopDraftPlayback()
        let frame = time.map { min(draft.frames, UInt64(max(0, ($0 * draft.sampleRate).rounded()))) }
        DDCaptureSetReplaceFrame(capture.pointer, frame ?? UInt64.max)
        isReplacing = frame != nil
        capturedDuration = frame.map { Double($0) / draft.sampleRate } ?? draft.duration
        livePeaks = []
        self.draft = nil
        state = .recording
        DDCaptureSetPaused(capture.pointer, false)
    }

    func finish(on deck: DeckPlayer, discard: Bool = false, reason: String? = nil) async {
        guard hasDraft else {
            if state == .saving { await job?.value }
            return
        }
        self.discard = discard || state == .armed
        message = reason
        state = .saving
        beginBackgroundSave()
        stopDraftPlayback()
        stopEngine()
        await job?.value
    }

    func handleRouteChange(on deck: DeckPlayer, inputInterrupted: Bool = false, deviceAttached: Bool = false) async {
        if deviceAttached { inputUnavailable = false; message = nil }
        if hasDraft, inputInterrupted || session.currentRoute.inputs.first?.uid != inputUID ||
            session.sampleRate != takeFormat?.sampleRate || engine?.isRunning != true {
            await finish(on: deck, reason: inputInterrupted ? "Audio was interrupted." : "Audio input changed.")
        } else if inputInterrupted, playing || preparingPlayback {
            stopPlayback(on: deck)
        }
        refreshInput()
    }

    func select(_ take: MemoTake, on deck: DeckPlayer? = nil) {
        guard state == .idle else { return }
        if let deck { stopPlayback(on: deck) }
        selectedID = take.id
        position = 0
        message = nil
    }

    func togglePlayback(on deck: DeckPlayer, range: ClosedRange<Double>? = nil) {
        if playing || preparingPlayback {
            stopPlayback(on: deck)
            return
        }
        message = nil
        if state == .paused {
            guard let draft, draft.duration > 0 else { return }
            startPlayback(bounds: range ?? (0 ... draft.duration), on: deck) { try await draft.composition() }
            return
        }
        guard state == .idle, let selected else { return }
        let url = store.url(for: selected)
        guard FileManager.default.fileExists(atPath: url.path) else {
            takes.removeAll { $0.id == selected.id }
            selectedID = takes.first?.id
            position = 0
            message = "This take was moved or deleted in Files."
            return
        }
        guard deck.acquireMemoAudio() else {
            message = deck.memoAudioUnavailableMessage
            return
        }
        savedAudition = true
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setSupportsMultichannelContent(false)
            try session.setActive(true)
            startPlayback(bounds: range ?? (0 ... selected.duration), on: deck) { AVURLAsset(url: url) }
        } catch {
            stopPlayback(on: deck)
            message = error.localizedDescription
        }
    }

    func seek(_ time: Double) {
        guard let duration = state == .paused ? draft?.duration : selected?.duration else { return }
        position = min(duration, max(0, time))
        previewPlayer?.seek(to: playbackTime(position), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func pollPlayback(on deck: DeckPlayer) {
        guard let previewPlayer, let previewEnd else { return }
        let itemDuration = previewPlayer.currentItem?.duration.seconds ?? .nan
        let end = itemDuration.isFinite && itemDuration > 0 ? min(previewEnd, itemDuration) : previewEnd
        let time = previewPlayer.currentTime().seconds
        if time.isFinite {
            position = min(end, max(0, time))
            if time >= end - 0.001 {
                stopPlayback(on: deck)
                position = end
                return
            }
        }
        if previewPlayer.currentItem?.status == .failed {
            message = previewPlayer.currentItem?.error?.localizedDescription ?? "Couldn’t play the take."
            stopPlayback(on: deck)
        } else if let previewStartTime {
            if previewPlayer.timeControlStatus == .playing {
                self.previewStartTime = nil
            } else if previewStartTime.duration(to: .now) > .seconds(5) {
                message = "Playback couldn’t start on the current audio output."
                stopPlayback(on: deck)
            }
        }
    }

    func stopPlayback(on deck: DeckPlayer) {
        stopDraftPlayback()
        if savedAudition {
            savedAudition = false
            releaseAudio(on: deck)
        }
    }

    private func startPlayback(bounds: ClosedRange<Double>, on deck: DeckPlayer,
                               asset: @escaping @MainActor () async throws -> AVAsset) {
        preparingPlayback = true
        previewTask = Task {
            do {
                let item = AVPlayerItem(asset: try await asset())
                guard !Task.isCancelled else { return }
                let player = AVPlayer(playerItem: item)
                previewPlayer = player
                previewEnd = bounds.upperBound
                item.forwardPlaybackEndTime = playbackTime(bounds.upperBound)
                if position < bounds.lowerBound || position >= bounds.upperBound { position = bounds.lowerBound }
                if position > 0 {
                    await player.seek(to: playbackTime(position), toleranceBefore: .zero, toleranceAfter: .zero)
                }
                guard !Task.isCancelled, previewPlayer === player else { return }
                previewStartTime = .now
                player.play()
                playing = true
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
                stopPlayback(on: deck)
            }
            guard !Task.isCancelled else { return }
            preparingPlayback = false
            previewTask = nil
        }
    }

    private func playbackTime(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }

    private func stopDraftPlayback() {
        previewTask?.cancel()
        previewTask = nil
        if playing, let time = previewPlayer?.currentTime().seconds, time.isFinite {
            position = min(previewEnd ?? time, max(0, time))
        }
        previewPlayer?.pause()
        previewPlayer?.replaceCurrentItem(with: nil)
        previewPlayer = nil
        previewEnd = nil
        previewStartTime = nil
        preparingPlayback = false
        playing = false
    }

    func delete(_ take: MemoTake, on deck: DeckPlayer) {
        stopPlayback(on: deck)
        do {
            try store.remove(take)
            takes.removeAll { $0.id == take.id }
        } catch { message = error.localizedDescription }
        if selectedID == take.id, !takes.contains(where: { $0.id == take.id }) {
            selectedID = takes.first?.id
            position = 0
        }
    }

    func addSample(range: ClosedRange<Double>, name: String, on deck: DeckPlayer) async -> URL? {
        guard !exportingSample else { return nil }
        let export: Task<URL, Error>
        if state == .paused, let draft {
            let format = deck.recorder.format
            export = Task.detached(priority: .utility) { [store] in
                try store.exportSample(draft, range: range, name: name, format: format)
            }
        } else if state == .idle, let selected {
            export = Task.detached(priority: .utility) { [store] in
                try store.exportSample(selected, range: range, name: name)
            }
        } else {
            return nil
        }
        stopPlayback(on: deck)
        exportingSample = true
        sampleExport = export
        defer {
            exportingSample = false
            sampleExport = nil
        }
        do {
            let url = try await export.value
            if state != .saving { message = "Clip saved" }
            return url
        } catch {
            if state != .saving { message = error.localizedDescription }
            return nil
        }
    }

    private func show(_ progress: MemoCaptureProgress) {
        if state == .armed { state = .recording }
        livePeaks = progress.peaks
        capturedDuration = progress.duration
        clipped = progress.clipped
    }

    private func showDraft(_ checkpoint: MemoDraft, revision: UInt64, frame: UInt64?) {
        guard state == .paused, let capture, DDCapturePauseRevision(capture.pointer) == revision else { return }
        draft = checkpoint
        position = frame.map { Double($0) / checkpoint.sampleRate } ?? min(capturedDuration, checkpoint.duration)
        capturedDuration = checkpoint.duration
    }

    private func complete(_ result: MemoCaptureResult, stage: URL, id: UUID, date: Date,
                          format: SidekickRecorder.Format, on deck: DeckPlayer) async {
        state = .saving
        beginBackgroundSave()
        stopDraftPlayback()
        stopEngine()
        draft = nil
        if let sampleExport { _ = await sampleExport.result }
        let lastNumber = takes.compactMap { take -> Int? in
            guard take.name.hasPrefix("Take ") else { return nil }
            return Int(take.name.dropFirst(5))
        }.max() ?? 0
        let baseName = "Take \(lastNumber + 1)"
        if discard {
            result.draft.removeSegments()
        } else if result.draft.segments.isEmpty {
            message = [message, result.warning ?? MemoError.empty.localizedDescription].compactMap { $0 }.joined(separator: " ")
        } else {
            let saved = await Task.detached(priority: .utility) { [store] in
                store.commit(result.draft, stage: stage, id: id, name: baseName, date: date, format: format)
            }.value
            for take in saved.takes.reversed() { insert(take) }
            message = [message, result.warning, saved.warning].compactMap { $0 }.joined(separator: " ")
        }
        releaseAudio(on: deck)
        job = nil
        state = .idle
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func insert(_ take: MemoTake) {
        takes.insert(take, at: 0)
        selectedID = take.id
        position = 0
        do { try store.writeMetadata(take) }
        catch { message = "Audio saved. Couldn’t update the take list. \(error.localizedDescription)" }
    }

    private func stopEngine() {
        if let capture { DDCaptureStop(capture.pointer) }
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        capture = nil
        inputUID = nil
        takeFormat = nil
    }

    private func releaseAudio(on deck: DeckPlayer) {
        if session.category == .playAndRecord { try? session.setPreferredInput(nil) }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        deck.releaseMemoAudio()
    }

    private func beginBackgroundSave() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save take") { [weak self] in
            guard let self, self.backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTask)
            self.backgroundTask = .invalid
        }
    }
}

private struct MemoCaptureProgress: Sendable {
    let peaks: [Float]
    let duration: Double
    let clipped: Bool
}

private struct MemoCaptureResult: Sendable {
    let draft: MemoDraft
    let warning: String?
}

private enum MemoCapture {
    static func write(
        _ capture: CaptureBuffer, stage: URL, store: MemoStore, sampleRate: Double, channels: UInt32,
        format: SidekickRecorder.Format, progress: @Sendable (MemoCaptureProgress) async -> Void,
        checkpoint: @Sendable (MemoDraft, UInt64, UInt64?) async -> Void
    ) async -> MemoCaptureResult {
        var frames: UInt64 = 0
        var waveform = MemoWaveform(sampleRate: sampleRate)
        var warning: String?
        var segments: [MemoSegment] = []
        var sourceFiles: Set<URL> = []
        var cursor: UInt64?
        var writer: RecordingWriter?
        var segmentURL: URL?
        var segmentFrames: UInt64 = 0
        var segmentPeaks = MemoWaveform(sampleRate: sampleRate)

        func sealSegment() throws {
            guard let current = writer, let url = segmentURL else { return }
            writer = nil
            segmentURL = nil
            try current.close()
            if segmentFrames > 0 {
                let segment = MemoSegment(url: url, frames: segmentFrames, peaks: segmentPeaks.summary)
                let writePosition = cursor ?? segments.reduce(0) { $0 + $1.frames }
                segments = MemoDraft.replacing(in: segments, at: writePosition, with: segment)
                cursor = writePosition + segmentFrames
                sourceFiles.insert(url)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            segmentFrames = 0
            segmentPeaks = MemoWaveform(sampleRate: sampleRate)
        }

        func draft() -> MemoDraft {
            MemoDraft(segments: segments, sampleRate: sampleRate, channels: channels, sourceFiles: sourceFiles)
        }

        defer { DDCaptureStop(capture.pointer) }
        do {
            var publishAfter: UInt64 = 0
            var storageCheck = UInt64(sampleRate * 2)
            var lastSample = ContinuousClock.now
            var sentPauseRevision: UInt64 = 0
            let pointer = capture.pointer
            guard let client = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels),
                  let buffer = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: 4096),
                  let samples = buffer.floatChannelData else { throw MemoError.invalidFormat }
            while true {
                let pauseRevision = DDCapturePauseRevision(pointer)
                let stopped = !DDCaptureIsEnabled(pointer)
                let producerIdle = !DDCaptureIsWriting(pointer)
                let finished = stopped && producerIdle
                let count = DDCaptureRead(pointer, samples[0], channels == 2 ? samples[1] : nil, buffer.frameCapacity)
                if count > 0 {
                    lastSample = .now
                    if writer == nil {
                        if cursor == nil {
                            let end = segments.reduce(0) { $0 + $1.frames }
                            let requested = DDCaptureTakeReplaceFrame(pointer)
                            cursor = min(end, requested)
                        }
                        let url = stage.deletingPathExtension().appendingPathExtension("part-\(sourceFiles.count).wav")
                        writer = try RecordingWriter(url: url, sampleRate: sampleRate, format: .wav, channels: channels)
                        segmentURL = url
                    }
                    buffer.frameLength = count
                    try writer?.write(buffer)
                    frames += UInt64(count)
                    segmentFrames += UInt64(count)
                    waveform.add(buffer, frames: count)
                    segmentPeaks.add(buffer, frames: count)
                    if segmentFrames * UInt64(3 * channels) >= 1_000_000_000 { try sealSegment() }
                    if frames >= publishAfter {
                        await progress(MemoCaptureProgress(peaks: waveform.live, duration: Double((cursor ?? 0) + segmentFrames) / sampleRate,
                                                           clipped: waveform.clipped))
                        publishAfter = frames + UInt64(sampleRate / 15)
                    }
                    if frames >= storageCheck {
                        if !store.hasStorage {
                            warning = MemoError.lowStorage.localizedDescription
                            DDCaptureStop(pointer)
                        }
                        storageCheck = frames + UInt64(sampleRate * 2)
                    }
                    if format == .wav, (max(draft().frames, (cursor ?? 0) + segmentFrames)) * UInt64(3 * channels) >= 4_200_000_000 {
                        warning = "Recording reached the WAV file size limit."
                        DDCaptureStop(pointer)
                    }
                } else if finished {
                    break
                } else {
                    if pauseRevision != 0 {
                        lastSample = .now
                        if producerIdle, sentPauseRevision != pauseRevision {
                            try sealSegment()
                            sentPauseRevision = pauseRevision
                            await checkpoint(draft(), pauseRevision, cursor)
                            cursor = nil
                            waveform = MemoWaveform(sampleRate: sampleRate)
                        }
                    } else if DDCaptureWaitingForSignal(pointer) {
                        lastSample = .now
                    } else if lastSample.duration(to: .now) > .seconds(3) {
                        warning = MemoError.noInput.localizedDescription
                        DDCaptureStop(pointer)
                    }
                    try await Task.sleep(for: .milliseconds(16))
                }
            }
            if DDCaptureStatus(pointer) != noErr { warning = "Audio input could not keep up. The captured portion was saved." }
            try sealSegment()
        } catch {
            // Complete each readable segment even if a write fails.
            try? sealSegment()
            warning = error.localizedDescription
        }
        return MemoCaptureResult(draft: draft(), warning: warning)
    }
}
