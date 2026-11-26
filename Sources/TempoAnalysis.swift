import Foundation

struct BeatGrid: Codable, Sendable {
    let origin: Double
    let interval: Double

    var barStart: Double { origin }

    func nearestBeat(to seconds: Double, duration: Double) -> Double {
        let last = floor((duration - origin) / interval)
        guard last >= 0 else { return seconds }
        let index = min(last, max(0, ((seconds - origin) / interval).rounded()))
        return origin + index * interval
    }
}

struct TrackTempo: Sendable {
    let bpm: Int
    let beatGrid: BeatGrid?
}

extension LocalTrack {
    func analyzeTempo() throws -> TrackTempo? {
        try TempoAnalysis.estimate(track: self)
    }
}

private enum TempoAnalysis {
    private static let sampleRate = 12_000.0
    private static let framesPerHop = 120
    private static let hopsPerSecond = sampleRate / Double(framesPerHop)
    private static let windowSeconds = 24.0
    private static let lagRange = 30 ... 100 // 200 to 60 BPM at 100 hops per second.

    static func estimate(track: LocalTrack) throws -> TrackTempo? {
        let duration = track.duration
        guard duration >= 6 else { return nil }
        let length = duration < 2 * windowSeconds ? duration : windowSeconds
        let lastStart = duration - length
        let starts = lastStart == 0 ? [0.0] : [0.0, 0.23, 0.5, 0.77, 1.0].map { $0 * lastStart }
        var scores = [Double](repeating: 0, count: lagRange.upperBound + 2)
        var windows: [(onsets: [Onset], accents: [Onset])] = []

        for start in starts {
            try Task.checkCancellation()
            let envelope = try onsets(track: track, start: start, length: length)
            guard let correlation = try correlations(envelope) else { continue }
            guard lagRange.contains(where: { correlation[$0] >= 0.25 }) else { continue }
            for lag in scores.indices { scores[lag] += correlation[lag] }
            windows.append(onsetPeaks(in: envelope, startingAt: start))
        }
        guard !windows.isEmpty else { return nil }

        // Repeated rhythmic subdivisions create extra peaks. Favor plausible beat periods
        // when their evidence is close while still allowing slower and faster tracks.
        func strength(_ lag: Int) -> Double {
            let bpm = 60 * hopsPerSecond / Double(lag)
            let distance = log2(bpm / 120.0) / 0.85
            return scores[lag] * exp(-0.5 * distance * distance)
        }

        let peaks = lagRange.filter { scores[$0] >= scores[$0 - 1] && scores[$0] >= scores[$0 + 1] }
        guard let preferred = peaks.max(by: { strength($0) < strength($1) }),
              scores[preferred] / Double(windows.count) >= 0.25 else { return nil }

        // Use a shorter beat period when it explains essentially as many onsets as its double.
        let halfPeriod = peaks.first {
            abs(2 * $0 - preferred) <= 2 && scores[$0] >= 0.94 * scores[preferred]
        }
        let lag = halfPeriod ?? preferred

        // Interpolate between hops to avoid quantizing the displayed BPM to whole lags.
        let before = scores[lag - 1], center = scores[lag], after = scores[lag + 1]
        let curvature = before - 2 * center + after
        let offset = curvature < 0 ? 0.5 * (before - after) / curvature : 0
        let bpm = 60 * hopsPerSecond / (Double(lag) + offset)
        // Fit the strongest attacks first so quieter subdivisions and swung notes don't
        // pull the grid off the beat. Use the wider set when the accents are too sparse.
        let grid = try estimateGrid(from: windows.map(\.accents), near: bpm)
            ?? estimateGrid(from: windows.map(\.onsets), near: bpm)
        return TrackTempo(bpm: Int((grid.map { 60 / $0.interval } ?? bpm).rounded()), beatGrid: grid)
    }

    private struct Onset {
        let time: Double
        let weight: Double
    }

    private struct PhaseFit {
        var x = 0.0
        var y = 0.0
        var weight = 0.0

        var strength: Double { weight > 0 ? hypot(x, y) / weight : 0 }
    }

    private static func onsetPeaks(in envelope: [Float], startingAt start: Double) -> (onsets: [Onset], accents: [Onset]) {
        let peak = envelope.max() ?? 0
        let minimum = 0.16 * peak
        let accentMinimum = 0.45 * peak
        var onsets: [Onset] = []
        var accents: [Onset] = []
        for index in 1 ..< (envelope.count - 1) {
            let value = envelope[index]
            guard value >= minimum, value > envelope[index - 1], value >= envelope[index + 1] else { continue }
            let time = start + Double(index) / hopsPerSecond
            onsets.append(Onset(time: time, weight: Double(value)))
            if value > accentMinimum {
                accents.append(Onset(time: time, weight: Double(value - accentMinimum)))
            }
        }
        return (onsets, accents)
    }

    private static func phaseFit(_ onsets: [Onset], bpm: Double) -> PhaseFit {
        let radiansPerSecond = 2 * Double.pi * bpm / 60
        return onsets.reduce(into: PhaseFit()) { fit, onset in
            let phase = onset.time * radiansPerSecond
            fit.x += cos(phase) * onset.weight
            fit.y += sin(phase) * onset.weight
            fit.weight += onset.weight
        }
    }

    private static func estimateGrid(from windows: [[Onset]], near bpm: Double) throws -> BeatGrid? {
        let windows = windows.filter { $0.count >= 8 }
        guard !windows.isEmpty else { return nil }

        // Refine tempo within each excerpt first, so a long gap between excerpts
        // doesn't determine the tempo solely by which beat happens to line up.
        var localBPM = bpm
        var localStrength = 0.0
        for step in -40 ... 40 {
            try Task.checkCancellation()
            let candidate = bpm + Double(step) * 0.05
            let strength = windows.reduce(0.0) { $0 + phaseFit($1, bpm: candidate).strength } / Double(windows.count)
            if strength > localStrength {
                localStrength = strength
                localBPM = candidate
            }
        }
        guard localStrength >= 0.45 else { return nil }

        // Fit an absolute phase shared by the sampled excerpts. Skip the grid when
        // the rhythm doesn't support a consistent beat across the track.
        let onsets = windows.flatMap { $0 }
        var bestFit = PhaseFit()
        var bestBPM = localBPM
        var bestScore = 0.0
        for step in -150 ... 150 {
            try Task.checkCancellation()
            let candidate = localBPM + Double(step) * 0.004
            let fit = phaseFit(onsets, bpm: candidate)
            let score = fit.strength - abs(Double(step)) * 0.0001
            if score > bestScore {
                bestFit = fit
                bestBPM = candidate
                bestScore = score
            }
        }
        guard bestFit.strength >= max(0.45, localStrength * 0.8) else { return nil }

        let interval = 60 / bestBPM
        let offset = atan2(bestFit.y, bestFit.x) * interval / (2 * .pi)
        // An onset near the file start can be estimated on either side of zero.
        // Within one analysis hop, keep that beat at the start of the file.
        let origin = abs(offset) < 1 / hopsPerSecond ? 0 : (offset < 0 ? offset + interval : offset)
        return BeatGrid(origin: origin, interval: interval)
    }

    private static func onsets(track: LocalTrack, start: Double, length: Double) throws -> [Float] {
        let decoder = try track.makeDecoder()
        try decoder.prepare(outputRate: sampleRate, position: start)
        let channels = Int(decoder.channels)
        let framesPerRead = 4096
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: framesPerRead * channels)
        defer { samples.deallocate() }

        // Measure growing energy in bass, midrange and treble, with extra weight on bass
        // transients so quieter subdivisions don't usually win over the kick.
        let bassCoefficient = Float(1 - exp(-2 * .pi * 160 / sampleRate))
        let midCoefficient = Float(1 - exp(-2 * .pi * 1800 / sampleRate))
        var filters = [BandFilter](repeating: BandFilter(), count: channels)
        var bassPower: Float = 0, midPower: Float = 0, treblePower: Float = 0
        var previousBass: Float = 0, previousMid: Float = 0, previousTreble: Float = 0
        var remaining = Int(length * sampleRate)
        var hop = 0
        var envelope: [Float] = []
        envelope.reserveCapacity(remaining / framesPerHop)

        while remaining > 0 {
            try Task.checkCancellation()
            let count = Int(try decoder.read(into: samples, frames: UInt32(min(remaining, framesPerRead))))
            guard count > 0 else { break }
            remaining -= count
            for frame in 0 ..< count {
                for channel in 0 ..< channels {
                    let sample = samples[frame * channels + channel]
                    let bands = filters[channel].split(sample, bassCoefficient: bassCoefficient, midCoefficient: midCoefficient)
                    bassPower += bands.bass * bands.bass
                    midPower += bands.mid * bands.mid
                    treblePower += bands.treble * bands.treble
                }
                hop += 1
                if hop == framesPerHop {
                    let scale = 4_000 / Float(framesPerHop * channels)
                    let bass = log1p(scale * bassPower)
                    let mid = log1p(scale * midPower)
                    let treble = log1p(scale * treblePower)
                    let rise = 1.5 * max(0, bass - previousBass)
                        + 0.8 * max(0, mid - previousMid)
                        + 0.45 * max(0, treble - previousTreble)
                    envelope.append(envelope.count < 5 ? 0 : rise)
                    (previousBass, previousMid, previousTreble) = (bass, mid, treble)
                    (bassPower, midPower, treblePower, hop) = (0, 0, 0, 0)
                }
            }
        }
        return envelope
    }

    private struct BandFilter {
        private var low: Float = 0
        private var mid: Float = 0

        mutating func split(_ sample: Float, bassCoefficient: Float,
                            midCoefficient: Float) -> (bass: Float, mid: Float, treble: Float) {
            low += bassCoefficient * (sample - low)
            mid += midCoefficient * (sample - mid)
            return (low, mid - low, sample - mid)
        }
    }

    private static func correlations(_ envelope: [Float]) throws -> [Double]? {
        guard envelope.count >= 500, let peak = envelope.max(), peak.isFinite, peak >= 0.4 else { return nil }
        let mean = envelope.reduce(0, +) / Float(envelope.count)
        let centered = envelope.map { Double($0 - mean) }
        var scores = [Double](repeating: 0, count: lagRange.upperBound + 2)
        for lag in (lagRange.lowerBound - 1) ... (lagRange.upperBound + 1) {
            try Task.checkCancellation()
            var cross: Double = 0, leftEnergy: Double = 0, rightEnergy: Double = 0
            for index in lag ..< centered.count {
                let left = centered[index - lag], right = centered[index]
                cross += left * right
                leftEnergy += left * left
                rightEnergy += right * right
            }
            let energy = sqrt(leftEnergy * rightEnergy)
            if energy > 0 { scores[lag] = cross / energy }
        }
        return scores
    }
}
