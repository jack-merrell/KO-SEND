import AVFoundation
import Foundation
import UIKit

@MainActor @Observable
final class SidekickRecorder {
    enum Format: String, CaseIterable, Codable, Sendable {
        case wav = "24-bit stereo WAV"
        case aac = "AAC/M4A"

        var fileExtension: String { self == .wav ? "wav" : "m4a" }
    }

    private(set) var enabled: Bool
    private(set) var format: Format
    private(set) var folder: LibraryFolder?
    private(set) var permission: AVAudioApplication.recordPermission
    var availability = "Connect the EP–136 in USB Multi mode."
    var ready = false
    private(set) var startedAt: TimeInterval?
    private(set) var saving = false
    private(set) var result: String?
    var onTakeFinished: (() -> Void)?

    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var take: CaptureBuffer?
    @ObservationIgnored private var stopReason: String?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    var busy: Bool { startedAt != nil || saving }
    var folderName: String { folder?.name ?? "On My iPhone / K.O.—SEND / Recordings" }
    var status: String {
        if saving { return "Saving recording…" }
        if startedAt != nil { return "Recording Sidekick main mix." }
        return availability
    }

    init(preferences: UserDefaults) {
        self.preferences = preferences
        enabled = preferences.bool(forKey: "recordMode")
        format = preferences.string(forKey: "recordFormat").flatMap(Format.init(rawValue:)) ?? .wav
        folder = preferences.data(forKey: "recordFolder").flatMap { try? JSONDecoder().decode(LibraryFolder.self, from: $0) }
        permission = AVAudioApplication.shared.recordPermission
    }

    func setEnabled(_ enabled: Bool) {
        guard !busy else { return }
        self.enabled = enabled
        result = nil
        preferences.set(enabled, forKey: "recordMode")
    }

    func updatePermission() { permission = AVAudioApplication.shared.recordPermission }

    func requestPermission() async {
        if AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
        }
        updatePermission()
    }

    func setFormat(_ format: Format) {
        guard !busy else { return }
        self.format = format
        preferences.set(format.rawValue, forKey: "recordFormat")
    }

    func setFolder(_ url: URL?) throws {
        guard !busy else { return }
        let selection = try url.map(LibraryFolderAccess.bookmark)
        let encoded = try selection.map { try JSONEncoder().encode($0) }
        folder = selection
        preferences.set(encoded, forKey: "recordFolder")
    }

    func start(using capture: CaptureBuffer, sampleRate: Double) {
        guard ready, !busy else { return }
        result = nil
        stopReason = nil
        take = capture
        DDCaptureStart(capture.pointer)
        startedAt = ProcessInfo.processInfo.systemUptime
        let date = Date()
        let format = format
        let folder = folder
        Task { [self] in
            let outcome = await Task.detached(priority: .utility) {
                await RecordingFile.write(capture, sampleRate: sampleRate, date: date, format: format, folder: folder)
            }.value
            startedAt = nil
            saving = false
            take = nil
            result = [stopReason, outcome].compactMap { $0 }.joined(separator: " ")
            stopReason = nil
            onTakeFinished?()
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
    }

    func checkCapture() {
        if let take, startedAt != nil, !DDCaptureIsEnabled(take.pointer) { stop() }
    }

    func stop(reason: String? = nil) {
        guard let take, !saving else { return }
        stopReason = reason
        saving = true
        startedAt = nil
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save Sidekick recording") { [weak self] in
                guard let self, self.backgroundTask != .invalid else { return }
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
        }
        DDCaptureStop(take.pointer)
    }
}

final class CaptureBuffer: @unchecked Sendable {
    let pointer: OpaquePointer

    init?() {
        guard let pointer = DDCaptureCreate() else { return nil }
        self.pointer = pointer
    }

    deinit { DDCaptureDestroy(pointer) }
}

private enum RecordingFile {
    private static let reserveBytes: Int64 = 16 * 1024 * 1024

    static func write(
        _ capture: CaptureBuffer, sampleRate: Double, date: Date, format: SidekickRecorder.Format, folder: LibraryFolder?
    ) async -> String {
        defer { DDCaptureStop(capture.pointer) }
        let files = FileManager.default
        do {
            let documents = try files.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let recordings = documents.appendingPathComponent("Recordings", isDirectory: true)
            try files.createDirectory(at: recordings, withIntermediateDirectories: true)
            let staging = try files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("Recording Staging", isDirectory: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            guard hasSpace(in: staging) else { return "Storage is too low to start a recording." }

            let dateFormat = DateFormatter()
            dateFormat.locale = Locale(identifier: "en_US_POSIX")
            dateFormat.dateFormat = "yyyy-MM-dd HH-mm-ss"
            let timestamp = dateFormat.string(from: date)
            let name = "Sidekick \(timestamp) \(UUID().uuidString.prefix(6)).\(format.fileExtension)"
            let staged = staging.appendingPathComponent(name)
            let written = await writeSamples(capture, to: staged, sampleRate: sampleRate, format: format)
            guard written.frames > 0 else {
                try? files.removeItem(at: staged)
                return written.warning ?? "No audio was captured."
            }
            let saved = try export(staged, defaultFolder: recordings, customFolder: folder)
            return [written.warning, saved].compactMap { $0 }.joined(separator: " ")
        } catch {
            return "Couldn't save the recording. \(error.localizedDescription)"
        }
    }

    private static func writeSamples(
        _ capture: CaptureBuffer, to url: URL, sampleRate: Double, format: SidekickRecorder.Format
    ) async -> (frames: UInt64, warning: String?) {
        var frames: UInt64 = 0
        var warning: String?
        do {
            let writer = try RecordingWriter(url: url, sampleRate: sampleRate, format: format)
            let pointer = capture.pointer
            var nextStorageCheck = UInt64(sampleRate * 2)
            var lastSample = ContinuousClock.now
            while true {
                // Check producer state before the read so the last in-flight slice can still be drained.
                let finished = !DDCaptureIsEnabled(pointer) && !DDCaptureIsWriting(pointer)
                let count = writer.read(from: pointer)
                if count > 0 {
                    lastSample = .now
                    try writer.write(count)
                    frames += UInt64(count)
                    if frames >= nextStorageCheck {
                        if !hasSpace(in: url.deletingLastPathComponent()) {
                            warning = "Recording stopped because storage is low."
                            DDCaptureStop(pointer)
                        }
                        nextStorageCheck = frames + UInt64(sampleRate * 2)
                    }
                    if format == .wav, frames >= 700_000_000 {
                        warning = "Recording reached the WAV file size limit."
                        DDCaptureStop(pointer)
                    }
                } else if finished {
                    break
                } else if lastSample.duration(to: .now) > .seconds(2) {
                    warning = "The Sidekick stopped sending USB audio."
                    DDCaptureStop(pointer)
                } else {
                    try await Task.sleep(for: .milliseconds(15))
                }
            }
            if DDCaptureStatus(pointer) != noErr {
                warning = "USB capture stopped early. Check the Sidekick connection."
            }
            try writer.close()
        } catch {
            DDCaptureStop(capture.pointer)
            warning = "Recording stopped early. \(error.localizedDescription)"
        }
        return (frames, warning)
    }

    private static func hasSpace(in directory: URL) -> Bool {
        guard let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else {
            return true
        }
        return Int64(capacity) > reserveBytes
    }

    private static func export(_ staged: URL, defaultFolder: URL, customFolder: LibraryFolder?) throws -> String {
        if let customFolder {
            do {
                let (access, _) = try LibraryFolderAccess.resolve(customFolder)
                defer { withExtendedLifetime(access) {} }
                let coordinator = NSFileCoordinator()
                var coordinationError: NSError?
                var moveResult: Result<Void, Error>?
                coordinator.coordinate(writingItemAt: access.url, options: [], error: &coordinationError) { directory in
                    moveResult = Result {
                        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey, .volumeIsLocalKey])
                        guard values.isDirectory == true, values.isUbiquitousItem != true, values.volumeIsLocal != false else {
                            throw CocoaError(.fileWriteNoPermission)
                        }
                        try FileManager.default.moveItem(at: staged, to: directory.appendingPathComponent(staged.lastPathComponent))
                    }
                }
                guard let moveResult else { throw coordinationError ?? CocoaError(.fileWriteUnknown) as NSError }
                try moveResult.get()
                return "Saved in \(customFolder.name) / \(staged.lastPathComponent)."
            } catch {
                // The staged take is still local and can be saved to the default folder.
            }
        }
        try FileManager.default.moveItem(at: staged, to: defaultFolder.appendingPathComponent(staged.lastPathComponent))
        let fallback = customFolder == nil ? "" : "Save folder unavailable. "
        return "\(fallback)Saved in On My iPhone / K.O.—SEND / Recordings / \(staged.lastPathComponent)."
    }
}

final class RecordingWriter {
    private var file: ExtAudioFileRef?
    let buffer: AVAudioPCMBuffer

    init(url: URL, sampleRate: Double, format: SidekickRecorder.Format, channels: UInt32 = 2) throws {
        guard let client = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: 4096) else {
            throw CocoaError(.fileWriteUnknown)
        }
        self.buffer = buffer
        var destination = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0, mChannelsPerFrame: channels,
            mBitsPerChannel: 0, mReserved: 0
        )
        if format == .wav {
            destination.mFormatID = kAudioFormatLinearPCM
            destination.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
            destination.mBitsPerChannel = 24
            destination.mFramesPerPacket = 1
            destination.mBytesPerFrame = 3 * channels
            destination.mBytesPerPacket = destination.mBytesPerFrame
        } else {
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &destination))
        }
        let fileType = format == .wav ? kAudioFileWAVEType : kAudioFileM4AType
        var opened: ExtAudioFileRef?
        try Self.check(ExtAudioFileCreateWithURL(url as CFURL, fileType, &destination, nil, 0, &opened))
        guard let opened else { throw CocoaError(.fileWriteUnknown) }
        file = opened
        var source = client.streamDescription.pointee
        do {
            try Self.check(ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat,
                                                   UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &source))
        } catch {
            try? close()
            throw error
        }
    }

    deinit { try? close() }

    func read(from capture: OpaquePointer) -> UInt32 {
        guard let channels = buffer.floatChannelData else { return 0 }
        return DDCaptureRead(capture, channels[0], buffer.format.channelCount == 2 ? channels[1] : nil, buffer.frameCapacity)
    }

    func write(_ frames: UInt32) throws {
        buffer.frameLength = frames
        try write(buffer)
    }

    func write(_ samples: AVAudioPCMBuffer) throws {
        guard let file else { throw CocoaError(.fileWriteUnknown) }
        try Self.check(ExtAudioFileWrite(file, samples.frameLength, samples.audioBufferList))
    }

    func close() throws {
        guard let opened = file else { return }
        file = nil
        try Self.check(ExtAudioFileDispose(opened))
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
