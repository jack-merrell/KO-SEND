import AVFoundation
import AudioToolbox
import Foundation
import ImageIO

struct AudioStatusError: LocalizedError {
    let operation: String
    let status: OSStatus

    var errorDescription: String? { "\(operation) failed (\(status))." }
}

struct TrackMetadata: Sendable {
    let title: String?
    let artist: String?
    let artwork: CGImage?
}

struct LocalTrack: Equatable, Sendable {
    static let formats = ["wav", "aif", "aiff", "mp3", "aac", "m4a"]

    private let instanceID = UUID()
    let url: URL
    let name: String
    let duration: Double
    private let access: LibraryFolderAccess

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.instanceID == rhs.instanceID }

    // The caller has already coordinated this read against the linked folder.
    static func open(_ url: URL, access: LibraryFolderAccess) throws -> LocalTrack {
        let decoder = try TrackDecoder(url: url)
        guard decoder.frameCount > 0 else { throw ImportError.empty }
        try decoder.prepare(outputRate: decoder.sourceFormat.mSampleRate, position: 0)
        var firstFrame = [Float](repeating: 0, count: Int(decoder.channels))
        let read = try firstFrame.withUnsafeMutableBufferPointer {
            try decoder.read(into: $0.baseAddress!, frames: 1)
        }
        guard read == 1 else { throw ImportError.empty }
        let name = SampleFiles.contains(url) ? SampleFiles.title(for: url) : url.lastPathComponent
        return LocalTrack(url: url, name: name, duration: decoder.duration, access: access)
    }

    func makeDecoder() throws -> TrackDecoder {
        try access.read(url) { try TrackDecoder(url: $0) }
    }

    func firstAudiblePosition() throws -> Double {
        let decoder = try makeDecoder()
        let rate = min(12_000, decoder.sourceFormat.mSampleRate)
        try decoder.prepare(outputRate: rate, position: 0)
        let channels = Int(decoder.channels)
        let blockSize: UInt32 = 4096
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: Int(blockSize) * channels)
        defer { samples.deallocate() }

        var framesScanned = 0
        let threshold: Float = 0.001 // −60 dBFS
        while true {
            let frames = Int(try decoder.read(into: samples, frames: blockSize))
            guard frames > 0 else { return 0 }
            if let sample = (0 ..< (frames * channels)).first(where: { abs(samples[$0]) >= threshold }) {
                return min(duration, Double(framesScanned + sample / channels) / rate)
            }
            framesScanned += frames
        }
    }

    func readMetadata() async -> TrackMetadata? {
        guard let asset = try? access.read(url, { AVURLAsset(url: $0) }),
              let items = try? await asset.load(.commonMetadata), !Task.isCancelled else { return nil }

        let title = await Self.firstText(for: .commonIdentifierTitle, in: items)
        let artist = await Self.firstText(for: .commonIdentifierArtist, in: items)
        let artwork = await Self.firstArtwork(in: items)
        return TrackMetadata(title: title, artist: artist, artwork: artwork)
    }

    private static func firstText(for identifier: AVMetadataIdentifier, in items: [AVMetadataItem]) async -> String? {
        for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier) {
            guard !Task.isCancelled else { return nil }
            guard let value = try? await item.load(.stringValue) else { continue }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

    private static func firstArtwork(in items: [AVMetadataItem]) async -> CGImage? {
        for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork) {
            guard !Task.isCancelled else { return nil }
            guard let data = try? await item.load(.dataValue),
                  let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { continue }
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 138,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) { return thumbnail }
        }
        return nil
    }

    func waveform() throws -> [Float] {
        let decoder = try makeDecoder()
        let rate = min(12_000, decoder.sourceFormat.mSampleRate)
        try decoder.prepare(outputRate: rate, position: 0)
        let channels = Int(decoder.channels)
        let blockSize: UInt32 = 8192
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: Int(blockSize) * channels)
        defer { samples.deallocate() }

        // Keep enough peaks to render the close-up without interpolating the overview.
        let binCount = 8192
        let framesPerBin = max(1, Int((decoder.duration * rate / Double(binCount)).rounded(.up)))
        var peaks: [Float] = []
        peaks.reserveCapacity(binCount)
        var framesInBin = 0
        var peak: Float = 0
        while true {
            try Task.checkCancellation()
            let count = Int(try decoder.read(into: samples, frames: blockSize))
            guard count > 0 else { break }
            var offset = 0
            while offset < count {
                let frames = min(framesPerBin - framesInBin, count - offset)
                let end = offset + frames
                for sample in (offset * channels) ..< (end * channels) {
                    peak = max(peak, abs(samples[sample]))
                }
                offset = end
                framesInBin += frames
                if framesInBin == framesPerBin {
                    peaks.append(peak)
                    framesInBin = 0
                    peak = 0
                }
            }
        }
        if framesInBin > 0 { peaks.append(peak) }
        let normalization = max(peaks.max() ?? 0, 0.01)
        return peaks.map { min($0 / normalization, 1) }
    }
}

enum ImportError: LocalizedError {
    case unsupportedFormat, unsupportedChannels, empty

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat: "Choose an unprotected WAV, AIFF, MP3, or AAC file."
        case .unsupportedChannels: "Choose a mono or stereo audio file."
        case .empty: "This audio file is empty."
        }
    }
}

final class TrackDecoder {
    private let file: ExtAudioFileRef
    let sourceFormat: AudioStreamBasicDescription
    let frameCount: Int64

    var duration: Double { Double(frameCount) / sourceFormat.mSampleRate }
    var channels: UInt32 { sourceFormat.mChannelsPerFrame }

    init(url: URL) throws {
        var openedFile: ExtAudioFileRef?
        try Self.check(ExtAudioFileOpenURL(url as CFURL, &openedFile), "Open audio file")
        guard let openedFile else { throw ImportError.unsupportedFormat }
        do {
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: format))
            try Self.check(ExtAudioFileGetProperty(openedFile, kExtAudioFileProperty_FileDataFormat, &size, &format),
                           "Read audio format")
            guard (1 ... 2).contains(format.mChannelsPerFrame) else { throw ImportError.unsupportedChannels }
            guard format.mSampleRate.isFinite, format.mSampleRate > 0 else { throw ImportError.unsupportedFormat }
            var frames: Int64 = 0
            size = UInt32(MemoryLayout.size(ofValue: frames))
            try Self.check(ExtAudioFileGetProperty(openedFile, kExtAudioFileProperty_FileLengthFrames, &size, &frames),
                           "Read track length")
            file = openedFile
            sourceFormat = format
            frameCount = frames
        } catch {
            ExtAudioFileDispose(openedFile)
            throw error
        }
    }

    deinit { ExtAudioFileDispose(file) }

    func prepare(outputRate: Double, position: Double) throws {
        let bytesPerFrame = channels * UInt32(MemoryLayout<Float>.size)
        var format = AudioStreamBasicDescription(
            mSampleRate: outputRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0
        )
        try Self.check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                               UInt32(MemoryLayout.size(ofValue: format)), &format), "Convert audio")
        if position > 0 {
            let frame = min(frameCount, Int64(position * sourceFormat.mSampleRate))
            try Self.check(ExtAudioFileSeek(file, frame), "Seek in audio file")
        }
    }

    func read(into samples: UnsafeMutablePointer<Float>, frames: UInt32) throws -> UInt32 {
        var count = frames
        var buffer = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: channels,
            mDataByteSize: frames * channels * UInt32(MemoryLayout<Float>.size),
            mData: samples
        ))
        try Self.check(ExtAudioFileRead(file, &count, &buffer), "Decode audio")
        return count
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw AudioStatusError(operation: operation, status: status) }
    }
}
