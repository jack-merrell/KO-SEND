import AVFoundation
import Observation
import SwiftUI

enum SampleFiles {
    static var folder: URL { URL.documentsDirectory.appendingPathComponent("Samples", isDirectory: true) }

    static func title(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("Memo ·") else { return name }
        guard let clock = name.range(of: #"\d{1,2}[: ]\d{2}(?=\s|$)"#, options: .regularExpression) else { return "Clip" }
        return "Clip " + name[clock].replacingOccurrences(of: " ", with: ":")
    }

    static func contains(_ url: URL) -> Bool {
        isLibraryFolder(url.deletingLastPathComponent())
    }

    static func isLibraryFolder(_ url: URL) -> Bool {
        guard url.lastPathComponent == folder.lastPathComponent else { return false }
        return url.resolvingSymlinksInPath().standardizedFileURL.path ==
            folder.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

final class PadBuffer: @unchecked Sendable {
    let pointer: OpaquePointer

    init(url: URL) throws {
        let audio = try AVAudioFile(forReading: url)
        let format = audio.processingFormat
        guard audio.length > 0 else { throw MemoError.empty }
        guard Double(audio.length) / format.sampleRate <= 30 else {
            throw PadError.tooLong
        }
        guard (1 ... 2).contains(format.channelCount),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(audio.length)) else {
            throw MemoError.invalidFormat
        }
        try audio.read(into: buffer)
        guard let data = buffer.floatChannelData, buffer.frameLength == audio.length,
              let pointer = DDPadCreate(data[0], format.channelCount == 2 ? data[1] : nil, buffer.frameLength, format.sampleRate)
        else { throw MemoError.invalidFormat }
        self.pointer = pointer
    }

    deinit { DDPadDestroy(pointer) }
}

private enum PadError: LocalizedError {
    case tooLong
    var errorDescription: String? { "Trim this clip to 30 seconds or less to assign it to a pad." }
}

@MainActor @Observable
final class SamplerPads {
    struct Slot: Equatable {
        var filename: String?
        var loading = false
        var ready = false
        var playing = false

        var name: String? { filename.map { SampleFiles.title(for: URL(fileURLWithPath: $0)) } }
    }

    static let padCounts = 3 ... Int(DDMaximumPads)
    private(set) var count: Int
    private(set) var slots: [Slot]
    var visible: Bool { didSet { preferences.set(visible, forKey: "showSamplePads") } }
    var channel: Int { didSet { preferences.set(channel, forKey: "samplePadChannel") } }
    var level: Double { didSet { preferences.set(level, forKey: "samplePadLevel") } }

    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var buffers: [PadBuffer?] = Array(repeating: nil, count: Int(DDMaximumPads))

    var playing: Bool { slots.contains(where: \.playing) }
    var visibleSlots: Range<Int> { 0 ..< count }

    init(preferences: UserDefaults) {
        self.preferences = preferences
        let filenames = preferences.dictionary(forKey: "samplePadAssignments") as? [String: String] ?? [:]
        let savedCount = preferences.integer(forKey: "samplePadCount")
        count = Self.padCounts.contains(savedCount) ? savedCount : 4
        slots = (0 ..< Int(DDMaximumPads)).map { Slot(filename: filenames[String($0)]) }
        visible = preferences.bool(forKey: "showSamplePads")
        channel = preferences.integer(forKey: "samplePadChannel") == 1 ? 1 : 0
        level = preferences.object(forKey: "samplePadLevel") as? Double ?? 0.25
    }

    func buffer(at slot: Int) -> PadBuffer? { buffers[slot] }

    func setCount(_ count: Int) {
        guard Self.padCounts.contains(count), count != self.count else { return }
        for slot in visibleSlots.dropFirst(count) {
            if let buffer = buffers[slot] { DDPadStop(buffer.pointer) }
            slots[slot].playing = false
        }
        self.count = count
        preferences.set(count, forKey: "samplePadCount")
    }

    func progress(at slot: Int) -> CGFloat {
        buffers[slot].map { CGFloat(DDPadPlaybackProgress($0.pointer)) } ?? 0
    }

    func setLoading(_ loading: Bool, at slot: Int) { slots[slot].loading = loading }

    @discardableResult
    func install(_ buffer: PadBuffer?, filename: String?, at slot: Int) -> PadBuffer? {
        let old = buffers[slot]
        if let old { DDPadStop(old.pointer) }
        buffers[slot] = buffer
        slots[slot] = Slot(filename: filename, ready: buffer != nil)
        let filenames = slots.enumerated().compactMap { index, slot in slot.filename.map { (String(index), $0) } }
        preferences.set(Dictionary(uniqueKeysWithValues: filenames), forKey: "samplePadAssignments")
        return old
    }

    func trigger(_ slot: Int) {
        guard let buffer = buffers[slot] else { return }
        DDPadTrigger(buffer.pointer)
        slots[slot].playing = true
    }

    func stop() {
        for slot in slots.indices {
            if let buffer = buffers[slot] { DDPadStop(buffer.pointer) }
            slots[slot].playing = false
        }
    }

    func updatePlaying() {
        for slot in slots.indices where slots[slot].playing {
            if let buffer = buffers[slot], !DDPadIsPlaying(buffer.pointer) { slots[slot].playing = false }
        }
    }
}

struct PadPlaybackFill: View {
    let pads: SamplerPads
    let slot: Int

    var body: some View {
        if pads.slots[slot].playing {
            TimelineView(.animation) { _ in
                GeometryReader { geometry in
                    Faceplate.orange.frame(width: geometry.size.width * pads.progress(at: slot))
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

struct SamplePadStrip: View {
    let player: DeckPlayer

    var body: some View {
        let pads = player.samplePads
        HStack(spacing: 5) {
            ForEach(pads.visibleSlots, id: \.self) { slot in
                let pad = pads.slots[slot]
                TransportKey(
                    enabled: pad.ready && !player.memoOwnsAudio,
                    name: "Pad \(slot + 1), \(pad.name ?? "empty")",
                    value: pad.playing ? "Playing" : nil,
                    style: KeyStyle(minimumHeight: 44, padPlayback: PadPlaybackFill(pads: pads, slot: slot)),
                    press: { player.firePad(slot) }
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PAD \(slot + 1)")
                        Text(pad.loading ? "Loading" : pad.name ?? "Empty")
                            .font(Faceplate.label(9)).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
