import AudioToolbox
import Foundation

final class PCMStream: @unchecked Sendable {
    let pointer: OpaquePointer

    init?() {
        guard let pointer = DDStreamCreate() else { return nil }
        self.pointer = pointer
    }

    deinit { DDStreamDestroy(pointer) }
}

final class StreamPump: @unchecked Sendable {
    private static let framesPerRead: UInt32 = 4096

    let stream: PCMStream
    private let queue = DispatchQueue(label: "KOSend.Decode", qos: .userInitiated)
    private let timer: DispatchSourceTimer
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: Int(framesPerRead) * 2)
    // From start until cancellation, the decoder is accessed only on queue.
    private var decoder: TrackDecoder?
    private let track: LocalTrack

    init(stream: PCMStream, track: LocalTrack, sampleRate: Double, position: Double,
         prepared: @escaping @Sendable (Result<Void, Error>) -> Void) {
        self.stream = stream
        self.track = track
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.refill() }
        timer.schedule(deadline: .distantFuture)
        queue.async { [weak self] in
            guard let self, !timer.isCancelled else { return }
            do {
                let decoder = try self.track.makeDecoder()
                try decoder.prepare(outputRate: sampleRate, position: position)
                self.decoder = decoder
                try fill()
                prepared(.success(()))
            } catch {
                timer.cancel()
                prepared(.failure(error))
            }
        }
        timer.activate()
    }

    deinit {
        timer.cancel()
        samples.deallocate()
    }

    func cancel() { timer.cancel() }

    func setRefilling(_ refilling: Bool) {
        queue.async { [weak self] in
            guard let self, !timer.isCancelled else { return }
            if refilling {
                timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
            } else {
                timer.schedule(deadline: .distantFuture)
            }
        }
    }

    private func refill() {
        do {
            try fill()
        } catch {
            let status = (error as? AudioStatusError)?.status ?? kAudio_ParamError
            DDStreamFinish(stream.pointer, status)
            timer.cancel()
        }
    }

    private func fill() throws {
        guard let decoder else { return }
        while !timer.isCancelled, DDStreamWritableFrames(stream.pointer) >= Self.framesPerRead {
            let count = try decoder.read(into: samples, frames: Self.framesPerRead)
            if count == 0 {
                DDStreamFinish(stream.pointer, noErr)
                timer.cancel()
                return
            }
            DDStreamWrite(stream.pointer, samples, count, decoder.channels)
        }
    }
}
