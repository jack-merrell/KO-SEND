import AVFoundation
import Foundation

struct MemoTake: Codable, Identifiable, Sendable {
    let id: UUID
    var name: String
    let created: Date
    let duration: Double
    let format: SidekickRecorder.Format
    let peaks: [Float]

    var filename: String { "\(id.uuidString).\(format.fileExtension)" }

    var needsShortName: Bool {
        name == "Take" || name == "Memo" || name.hasPrefix("Memo ·")
    }

}

struct MemoStore: Sendable {
    let folder: URL
    private var staging: URL { folder.appendingPathComponent(".staging", isDirectory: true) }
    private var metadata: URL { folder.appendingPathComponent(".metadata", isDirectory: true) }

    init(documents: URL = URL.documentsDirectory) {
        let current = documents.appendingPathComponent("Takes", isDirectory: true)
        let legacy = documents.appendingPathComponent("Memos", isDirectory: true)
        let files = FileManager.default
        if files.fileExists(atPath: legacy.path), !files.fileExists(atPath: current.path) {
            do {
                try files.moveItem(at: legacy, to: current)
            } catch {
                folder = legacy
                return
            }
        }
        folder = current
    }

    func takes() throws -> [MemoTake] {
        let files = FileManager.default
        guard files.fileExists(atPath: folder.path) else { return [] }
        var entries: [MemoTake] = []
        for url in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey]) {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let format = SidekickRecorder.Format.allCases.first(where: { $0.fileExtension == url.pathExtension })
            else { continue }
            if let data = try? Data(contentsOf: metadataURL(for: id)),
               let take = try? JSONDecoder().decode(MemoTake.self, from: data), take.id == id, take.format == format {
                entries.append(take)
                continue
            }
            // Audio committed before its metadata can still be recovered on the next launch.
            guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { continue }
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now
            let duration = Double(file.length) / file.processingFormat.sampleRate
            var waveform = MemoWaveform(sampleRate: file.processingFormat.sampleRate)
            if let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) {
                while file.framePosition < file.length {
                    guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 else { break }
                    waveform.add(buffer, frames: buffer.frameLength)
                }
            }
            let recovered = MemoTake(id: id, name: "Take",
                                     created: created, duration: duration, format: format, peaks: waveform.summary)
            entries.append(recovered)
        }
        entries.sort { $0.created == $1.created ? $0.id.uuidString < $1.id.uuidString : $0.created > $1.created }
        var usedNames = Set(entries.map(\.name))
        var number = 1
        for index in entries.indices.reversed() where entries[index].needsShortName {
            while usedNames.contains("Take \(number)") { number += 1 }
            entries[index].name = "Take \(number)"
            usedNames.insert(entries[index].name)
            try? writeMetadata(entries[index])
        }
        return entries
    }

    func writeMetadata(_ take: MemoTake) throws {
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try JSONEncoder().encode(take).write(to: metadataURL(for: take.id), options: .atomic)
    }

    func remove(_ take: MemoTake) throws {
        try FileManager.default.removeItem(at: url(for: take))
        try? FileManager.default.removeItem(at: metadataURL(for: take.id))
    }

    private func metadataURL(for id: UUID) -> URL {
        metadata.appendingPathComponent("\(id.uuidString).json")
    }

    func url(for take: MemoTake) -> URL { folder.appendingPathComponent(take.filename) }

    func makeStage(id: UUID, format: SidekickRecorder.Format) throws -> URL {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        guard hasStorage else { throw MemoError.lowStorage }
        return staging.appendingPathComponent("\(id.uuidString).\(format.fileExtension)")
    }

    var hasStorage: Bool {
        guard let bytes = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else {
            return true
        }
        return bytes > 16 * 1024 * 1024
    }

    func publish(_ file: URL, as take: MemoTake) throws {
        try FileManager.default.moveItem(at: file, to: url(for: take))
    }

    func exportSample(_ take: MemoTake, range: ClosedRange<Double>, name: String) throws -> URL {
        try exportSample(name: name, format: take.format) { stage in
            try writeSelection(take, range: range, to: stage)
        }
    }

    func exportSample(_ draft: MemoDraft, range: ClosedRange<Double>, name: String,
                      format: SidekickRecorder.Format) throws -> URL {
        let selection = draft.selection(range)
        guard !selection.segments.isEmpty else { throw MemoError.empty }
        return try exportSample(name: name, format: format) { stage in
            try join(selection, at: stage, format: format)
        }
    }

    private func exportSample(name: String, format: SidekickRecorder.Format, write: (URL) throws -> Void) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: SampleFiles.folder, withIntermediateDirectories: true)
        let stage = try makeStage(id: UUID(), format: format)
        defer { try? files.removeItem(at: stage) }
        try write(stage)

        let invalidNameCharacters = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let cleanName = name.components(separatedBy: invalidNameCharacters).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let base = cleanName.isEmpty ? "Clip" : String(cleanName.prefix(18))
        var number = 1
        while true {
            let title = number == 1 ? base : "\(base) \(number)"
            let url = SampleFiles.folder.appendingPathComponent(title).appendingPathExtension(format.fileExtension)
            do {
                try files.moveItem(at: stage, to: url)
                return url
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }

    private func writeSelection(_ take: MemoTake, range: ClosedRange<Double>, to stage: URL) throws {
        let source = try AVAudioFile(forReading: url(for: take))
        let format = source.processingFormat
        let rate = format.sampleRate
        let first = min(source.length, AVAudioFramePosition((range.lowerBound * rate).rounded()))
        let last = min(source.length, AVAudioFramePosition((range.upperBound * rate).rounded()))
        guard last > first else { throw MemoError.empty }
        let writer = try RecordingWriter(url: stage, sampleRate: rate, format: take.format, channels: format.channelCount)
        source.framePosition = first
        while source.framePosition < last {
            guard hasStorage else { throw MemoError.lowStorage }
            let count = UInt32(min(Int64(writer.buffer.frameCapacity), last - source.framePosition))
            try source.read(into: writer.buffer, frameCount: count)
            guard writer.buffer.frameLength > 0 else { throw MemoError.empty }
            try writer.write(writer.buffer.frameLength)
        }
        try writer.close()
    }
}

enum MemoError: LocalizedError {
    case unavailable, sidekickAuxUnavailable, invalidFormat, lowStorage, empty, inputChanged, noInput

    var errorDescription: String? {
        switch self {
        case .unavailable: "Connect a USB-C audio interface or the Sidekick."
        case .sidekickAuxUnavailable: "Sidekick AUX needs the eight-channel USB return. Enable USB OUT on the Sidekick and use USB Multi."
        case .invalidFormat: "This input must provide mono or stereo audio."
        case .lowStorage: "Storage is too low to continue recording."
        case .empty: "No audio was captured."
        case .inputChanged: "The selected audio input changed."
        case .noInput: "The input stopped sending audio."
        }
    }
}

struct MemoWaveform {
    private let liveInterval: Int
    private var liveFrames = 0
    private var livePeak: Float = 0
    private var summaryStride = 1
    private var summaryBins = 0
    private var summaryPeak: Float = 0
    private var bins: [Float] = []
    private(set) var live: [Float] = []
    private(set) var clipped = false

    init(sampleRate: Double) { liveInterval = max(1, Int(sampleRate / 20)) }

    var summary: [Float] {
        var result = bins
        if summaryBins > 0 || liveFrames > 0 { result.append(max(livePeak, summaryPeak)) }
        return result
    }

    mutating func add(_ buffer: AVAudioPCMBuffer, frames: UInt32) {
        guard let channels = buffer.floatChannelData else { return }
        let stereo = buffer.format.channelCount == 2
        for frame in 0 ..< Int(frames) {
            let peak = stereo ? max(abs(channels[0][frame]), abs(channels[1][frame])) : abs(channels[0][frame])
            clipped = clipped || peak >= 0.999
            livePeak = max(livePeak, min(1, peak))
            liveFrames += 1
            if liveFrames == liveInterval {
                live.append(livePeak)
                summaryPeak = max(summaryPeak, livePeak)
                summaryBins += 1
                livePeak = 0
                liveFrames = 0
                if summaryBins == summaryStride {
                    bins.append(summaryPeak)
                    summaryPeak = 0
                    summaryBins = 0
                    if bins.count == 8192 {
                        for i in 0 ..< 4096 { bins[i] = max(bins[2 * i], bins[2 * i + 1]) }
                        bins.removeLast(4096)
                        summaryStride *= 2
                    }
                }
            }
        }
        if live.count > 160 { live.removeFirst(live.count - 160) }
    }
}

struct MemoSegment: Sendable {
    let url: URL
    let frames: UInt64
    let peaks: [Float]
    let offset: UInt64
    let sourceFrames: UInt64

    init(url: URL, frames: UInt64, peaks: [Float], offset: UInt64 = 0, sourceFrames: UInt64? = nil) {
        self.url = url
        self.frames = frames
        self.peaks = peaks
        self.offset = offset
        self.sourceFrames = sourceFrames ?? frames
    }

    var isWholeFile: Bool { offset == 0 && frames == sourceFrames }

    func slice(_ range: Range<UInt64>) -> MemoSegment {
        guard range != 0 ..< frames else { return self }
        var cropped: [Float] = []
        if !peaks.isEmpty {
            let from = Int(Double(range.lowerBound) / Double(frames) * Double(peaks.count))
            let to = Int(ceil(Double(range.upperBound) / Double(frames) * Double(peaks.count)))
            cropped = Array(peaks[from ..< min(peaks.count, to)])
        }
        return MemoSegment(url: url, frames: range.count64, peaks: cropped, offset: offset + range.lowerBound,
                           sourceFrames: sourceFrames)
    }
}

private extension Range where Bound == UInt64 {
    var count64: UInt64 { upperBound - lowerBound }
}

struct MemoDraft: Sendable {
    let segments: [MemoSegment]
    let sampleRate: Double
    let channels: UInt32
    let sourceFiles: Set<URL>

    var frames: UInt64 { segments.reduce(0) { $0 + $1.frames } }
    var duration: Double { Double(frames) / sampleRate }

    var peaks: [Float] {
        let totalFrames = frames
        guard totalFrames > 0 else { return [] }
        let count = max(1, min(8192, Int(ceil(duration * 20))))
        var result = [Float](repeating: 0, count: count)
        var cursor: UInt64 = 0
        for segment in segments {
            for (index, peak) in segment.peaks.enumerated() {
                let scale = Double(count) / Double(totalFrames)
                let width = Double(segment.frames) / Double(segment.peaks.count)
                let first = min(count - 1, Int((Double(cursor) + Double(index) * width) * scale))
                let last = min(count, max(first + 1, Int(ceil((Double(cursor) + Double(index + 1) * width) * scale))))
                for bin in first ..< last { result[bin] = max(result[bin], peak) }
            }
            cursor += segment.frames
        }
        return result
    }

    func selection(_ range: ClosedRange<Double>) -> MemoDraft {
        let first = UInt64((max(0, min(duration, range.lowerBound)) * sampleRate).rounded())
        let last = UInt64((max(0, min(duration, range.upperBound)) * sampleRate).rounded())
        var cursor: UInt64 = 0
        var selected: [MemoSegment] = []
        for segment in segments {
            let end = cursor + segment.frames
            let lower = max(cursor, first)
            let upper = min(end, last)
            if lower < upper { selected.append(segment.slice((lower - cursor) ..< (upper - cursor))) }
            cursor = end
        }
        // The draft retains ownership of its source files.
        return MemoDraft(segments: selected, sampleRate: sampleRate, channels: channels, sourceFiles: [])
    }

    static func replacing(in timeline: [MemoSegment], at frame: UInt64, with segment: MemoSegment) -> [MemoSegment] {
        var prefix: [MemoSegment] = []
        var suffix: [MemoSegment] = []
        var cursor: UInt64 = 0
        let end = frame + segment.frames
        for existing in timeline {
            let next = cursor + existing.frames
            if cursor < frame {
                prefix.append(existing.slice(0 ..< min(existing.frames, frame - cursor)))
            }
            if next > end {
                suffix.append(existing.slice((end > cursor ? end - cursor : 0) ..< existing.frames))
            }
            cursor = next
        }
        return prefix + [segment] + suffix
    }

    func composition() async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MemoError.empty }

        let scale = CMTimeScale(sampleRate.rounded())
        var cursor = CMTime.zero
        for segment in segments {
            let asset = AVURLAsset(url: segment.url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else { throw MemoError.empty }
            let sourceRange = try await source.load(.timeRange)
            let range = CMTimeRange(start: sourceRange.start + CMTime(value: Int64(segment.offset), timescale: scale),
                                    duration: CMTime(value: Int64(segment.frames), timescale: scale))
            try track.insertTimeRange(range, of: source, at: cursor)
            cursor = cursor + range.duration
        }
        return composition
    }

    func removeSegments() {
        for url in sourceFiles { try? FileManager.default.removeItem(at: url) }
    }
}

extension MemoStore {
    func commit(_ draft: MemoDraft, stage: URL, id: UUID, name: String, date: Date, format: SidekickRecorder.Format)
        -> (takes: [MemoTake], warning: String?) {
        do {
            let take = MemoTake(id: id, name: name, created: date, duration: draft.duration, format: format, peaks: draft.peaks)
            if let segment = draft.segments.first, draft.segments.count == 1, segment.isWholeFile, format == .wav {
                try publish(segment.url, as: take)
            } else {
                try join(draft, at: stage, format: format)
                try publish(stage, as: take)
            }
            draft.removeSegments()
            return ([take], nil)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            // Publishing the closed WAV segments uses no extra audio storage.
            var recovered: [MemoTake] = []
            for (index, segment) in draft.segments.enumerated() {
                let label = draft.segments.count > 1 ? "\(name) · Part \(index + 1)" : name
                let take = MemoTake(id: UUID(), name: label, created: date, duration: Double(segment.frames) / draft.sampleRate,
                                    format: .wav, peaks: segment.peaks)
                let shared = draft.segments.filter { $0.url == segment.url }.count > 1
                if segment.isWholeFile && !shared {
                    if (try? publish(segment.url, as: take)) != nil { recovered.append(take) }
                } else {
                    let part = stage.deletingPathExtension().appendingPathExtension("recovery-\(index).wav")
                    let slice = MemoDraft(segments: [segment], sampleRate: draft.sampleRate, channels: draft.channels,
                                          sourceFiles: [])
                    defer { try? FileManager.default.removeItem(at: part) }
                    if (try? join(slice, at: part, format: .wav)) != nil,
                       (try? publish(part, as: take)) != nil { recovered.append(take) }
                }
            }
            if recovered.count == draft.segments.count { draft.removeSegments() }
            let warning = switch recovered.count {
            case draft.segments.count: "Couldn’t finish the selected format. Saved the audio as WAV."
            case 0: "Couldn’t save the take to Files."
            default: "Couldn’t save the whole take. Saved the recoverable parts as WAV."
            }
            return (recovered, "\(warning) \(error.localizedDescription)")
        }
    }

    private func join(_ draft: MemoDraft, at stage: URL, format: SidekickRecorder.Format) throws {
        guard hasStorage else { throw MemoError.lowStorage }
        let writer = try RecordingWriter(url: stage, sampleRate: draft.sampleRate, format: format, channels: draft.channels)
        for segment in draft.segments {
            let source = try AVAudioFile(forReading: segment.url)
            let end = AVAudioFramePosition(segment.offset + segment.frames)
            guard end <= source.length else { throw MemoError.empty }
            source.framePosition = AVAudioFramePosition(segment.offset)
            while source.framePosition < end {
                let count = UInt32(min(Int64(writer.buffer.frameCapacity), end - source.framePosition))
                try source.read(into: writer.buffer, frameCount: count)
                guard writer.buffer.frameLength > 0 else { throw MemoError.empty }
                try writer.write(writer.buffer.frameLength)
            }
        }
        try writer.close()
    }
}
