import AVFAudio
import Accelerate
import Foundation

/// Silences the microphone while all it hears is the other side coming out of the loudspeakers.
///
/// Loudspeakers and their processing distort, so the echo cannot be subtracted. Its level is
/// predictable: at a given volume it sits a steady distance below what was played. The gate learns
/// that distance per frequency band, and opens only for sound that clearly exceeds the echo it
/// predicts. While nothing is playing the microphone passes through unchanged.
///
/// Microphone audio comes back late, once the matching stretch of the other side is known, but
/// every sample comes back: transcript times are counted in samples.
public final class EchoGate {
    /// Every tuning value, in decibels or 20 ms frames.
    enum Tuning {
        static let frameSeconds = 0.02
        static let bandEdges: [Double] = [200, 400, 700, 1100, 1700, 2600, 4000]
        /// How far above the predicted echo a band must be to count as someone speaking.
        static let margin: Float = 8
        /// How many of the bands must be that far above.
        static let speakingBands = 3
        /// Band level below which nothing counts as playing.
        static let playingFloor: Float = -45
        static let microphoneFloor: Float = -60
        /// Level below which the microphone is switched off rather than quiet.
        static let microphoneSilent: Float = -75
        /// The echo's distance is the median over this many recent playing frames.
        static let learnedFrames = 400
        static let learnedMinimum = 50
        /// How fast an echo dies away in the room.
        static let decayPerFrame: Float = 1.5
        /// How far the microphone's clock may run ahead of the other side's.
        static let clockSlack = 2
        /// Enough speaking frames among this many neighbours open the gate.
        static let neighbours = 4, neighboursSpeaking = 5
        static let openBefore = 5, openAfter = 9
        /// How long to wait for the other side's audio before taking it as silence. A tap that has
        /// nothing to deliver reports that up to two seconds late, and either side can fall behind.
        static let patience = 150
    }

    public struct Output {
        public var chunk: AudioChunk
        /// Nothing of the microphone is left in this chunk.
        public var muted: Bool
    }

    private struct Frame {
        var slot: Int
        var hostTime: UInt64
        var samples: [Float]
        var bands: [Float]
        var speaking = false
        var open = false
    }

    private let secondsPerHostTick: Double
    private var spectrum: BandLevels?
    private var format: AVAudioFormat?
    private var played: [Int: [Float]] = [:]
    private var newestPlayed = Int.min
    private var playedRest: [Float] = [], microphoneRest: [Float] = []
    /// Frames not yet given back. The first `judged` have been compared with the predicted echo;
    /// up to `neighbours + openBefore` later frames still decide whether one of them opens.
    private var frames: [Frame] = []
    private var judged = 0
    /// Frames already given back that can still hold later ones open or count as neighbours.
    private var past: [Frame] = []
    private var lingering: [Float] = []
    private var lingeringSlot = 0
    private var distances: [[Float]] = []
    private var sinceLearned = 0
    private var distance = [Float](repeating: 0, count: Tuning.bandEdges.count - 1)
    private var gain: Float = 1

    public init(secondsPerHostTick: Double = ChannelClock.machSecondsPerTick()) { self.secondsPerHostTick = secondsPerHostTick }

    /// The other side's audio, in the same format as the microphone's.
    public func reference(_ chunk: AudioChunk) {
        for frame in cut(chunk, rest: &playedRest) {
            played[frame.slot] = zip(frame.bands, played[frame.slot] ?? frame.bands).map(max)
            newestPlayed = max(newestPlayed, frame.slot)
        }
    }

    public func microphone(_ chunk: AudioChunk) -> [Output] {
        format = chunk.buffer.format
        frames += cut(chunk, rest: &microphoneRest)
        return release(everything: false)
    }

    /// Gives back what is still held, at the end of the recording or before the format changes.
    public func flush() -> [Output] {
        if !microphoneRest.isEmpty, let last = frames.last ?? past.last {
            let length = last.samples.count
            frames.append(Frame(slot: last.slot + 1, hostTime: last.hostTime + ticks(Double(length) / (format?.sampleRate ?? 16_000)),
                                samples: microphoneRest, bands: levels(microphoneRest, rate: format?.sampleRate ?? 16_000)))
        } else if !microphoneRest.isEmpty {
            frames.append(Frame(slot: 0, hostTime: 0, samples: microphoneRest, bands: levels(microphoneRest, rate: format?.sampleRate ?? 16_000)))
        }
        microphoneRest = []
        return release(everything: true)
    }

    /// Forgets the echo's distance, for a microphone that has been replaced.
    public func resetMicrophone() {
        distances = []; sinceLearned = 0
        distance = distance.map { _ in 0 }
    }

    // MARK: deciding

    private func release(everything: Bool) -> [Output] {
        guard let newest = frames.last?.slot else { return [] }
        while judged < frames.count {
            let slot = frames[judged].slot
            guard everything || newestPlayed >= slot + Tuning.clockSlack || newest - slot >= Tuning.patience else { break }
            judge(judged)
            judged += 1
        }
        let ahead = everything ? 0 : Tuning.neighbours + Tuning.openBefore
        let count = judged - ahead
        guard count > 0 else { return [] }

        let all = past + frames[..<judged]
        let opens = all.indices.map { i in
            let near = max(0, i - Tuning.neighbours)...min(all.count - 1, i + Tuning.neighbours)
            return all[near].count(where: \.speaking) >= Tuning.neighboursSpeaking
        }
        var done = Array(frames[..<count])
        for i in done.indices {
            let at = past.count + i
            done[i].open = opens[max(0, at - Tuning.openAfter)...min(opens.count - 1, at + Tuning.openBefore)].contains(true)
        }
        frames.removeFirst(count); judged -= count
        past = Array((past + done).suffix(Tuning.openAfter + Tuning.neighbours))
        if let oldest = frames.first?.slot { played = played.filter { $0.key >= oldest - 1 } }
        return output(done)
    }

    private func judge(_ index: Int) {
        let frame = frames[index]
        let steps = Float(max(1, min(1000, frame.slot - lingeringSlot)))
        lingeringSlot = frame.slot
        if lingering.isEmpty { lingering = distance.map { _ in -90 } }
        lingering = lingering.map { max(-90, $0 - Tuning.decayPerFrame * steps) }
        for slot in frame.slot...(frame.slot + Tuning.clockSlack) {
            if let level = played[slot] { lingering = zip(lingering, level).map(max) }
        }
        guard Self.sum(lingering) > Tuning.playingFloor else {
            frames[index].speaking = true
            return
        }
        if let now = played[frame.slot], Self.sum(now) > Tuning.playingFloor,
           Self.sum(frame.bands) > Tuning.microphoneSilent { learn(zip(frame.bands, lingering).map(-)) }
        let clear = zip(frame.bands, zip(lingering, distance)).count { level, echo in
            level - Self.sum([echo.0 + echo.1, Tuning.microphoneFloor]) > Tuning.margin
        }
        frames[index].speaking = clear >= Tuning.speakingBands
    }

    private func learn(_ observed: [Float]) {
        distances.append(observed)
        if distances.count > Tuning.learnedFrames { distances.removeFirst() }
        sinceLearned += 1
        guard distances.count >= Tuning.learnedMinimum, sinceLearned >= 10 else { return }
        sinceLearned = 0
        distance = distance.indices.map { band in
            let sorted = distances.map { $0[band] }.sorted()
            return sorted[sorted.count / 2]
        }
    }

    /// Adds levels given in decibels.
    private static func sum(_ levels: [Float]) -> Float { 10 * log10(levels.reduce(0) { $0 + pow(10, $1 / 10) }) }

    // MARK: samples

    private func output(_ done: [Frame]) -> [Output] {
        guard let first = done.first, let format else { return [] }
        let count = done.reduce(0) { $0 + $1.samples.count }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return [] }
        buffer.frameLength = AVAudioFrameCount(count)
        let step = Float(1 / (0.005 * format.sampleRate))      // a short fade, so opening does not click
        var at = 0, muted = true
        for frame in done {
            let target: Float = frame.open ? 1 : 0
            for sample in frame.samples {
                gain = gain < target ? min(target, gain + step) : max(target, gain - step)
                if gain > 0 { muted = false }
                Self.write(sample * gain, to: buffer, at: at)
                at += 1
            }
        }
        return [Output(chunk: AudioChunk(channel: .me, buffer: buffer, hostTime: first.hostTime), muted: muted)]
    }

    private func ticks(_ seconds: Double) -> UInt64 { UInt64(max(0, seconds / secondsPerHostTick).rounded()) }

    /// Cuts a chunk into frames placed on the shared clock, carrying an unfinished one over.
    private func cut(_ chunk: AudioChunk, rest: inout [Float]) -> [Frame] {
        let rate = chunk.buffer.format.sampleRate
        let length = Int((rate * Tuning.frameSeconds).rounded())
        let early = ticks(Double(rest.count) / rate)
        let start = chunk.hostTime > early ? chunk.hostTime - early : 0
        let samples = rest + Self.read(chunk.buffer)
        var frames: [Frame] = []
        var at = 0
        while at + length <= samples.count {
            let part = Array(samples[at..<at + length])
            let time = start + ticks(Double(at) / rate)
            frames.append(Frame(slot: Int((Double(time) * secondsPerHostTick / Tuning.frameSeconds).rounded()), hostTime: time,
                                samples: part, bands: levels(part, rate: rate)))
            at += length
        }
        rest = Array(samples[at...])
        return frames
    }

    private func levels(_ samples: [Float], rate: Double) -> [Float] {
        if spectrum?.rate != rate { spectrum = BandLevels(rate: rate, edges: Tuning.bandEdges) }
        return spectrum!.levels(samples)
    }

    private static func read(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let count = Int(buffer.frameLength)
        if let data = buffer.floatChannelData { return Array(UnsafeBufferPointer(start: data[0], count: count)) }
        if let data = buffer.int16ChannelData { return (0..<count).map { Float(data[0][$0]) / 32768 } }
        if let data = buffer.int32ChannelData { return (0..<count).map { Float(Double(data[0][$0]) / 2_147_483_648) } }
        return [Float](repeating: 0, count: count)
    }

    private static func write(_ value: Float, to buffer: AVAudioPCMBuffer, at index: Int) {
        if let data = buffer.floatChannelData { data[0][index] = value }
        else if let data = buffer.int16ChannelData { data[0][index] = Int16(max(-32768, min(32767, (value * 32768).rounded()))) }
        else if let data = buffer.int32ChannelData { data[0][index] = Int32(max(-2_147_483_648, min(2_147_483_647, (Double(value) * 2_147_483_648).rounded()))) }
    }
}

/// The level of a short stretch of audio in each of a few frequency bands, in decibels.
private struct BandLevels {
    let rate: Double
    private let size: Int
    private let ranges: [Range<Int>]
    private let window: [Float]
    private let transform: vDSP.DiscreteFourierTransform<Float>

    init?(rate: Double, edges: [Double]) {
        self.rate = rate
        var size = 256
        while Double(size) < rate * EchoGate.Tuning.frameSeconds { size *= 2 }
        guard let transform = try? vDSP.DiscreteFourierTransform(count: size, direction: .forward, transformType: .complexComplex, ofType: Float.self) else { return nil }
        self.size = size; self.transform = transform
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                             count: Int((rate * EchoGate.Tuning.frameSeconds).rounded()), isHalfWindow: false)
        ranges = zip(edges, edges.dropFirst()).map { low, high in
            let bin = { (f: Double) in min(size / 2, Int((f * Double(size) / rate).rounded(.up))) }
            return bin(low)..<max(bin(low), bin(high))
        }
    }

    func levels(_ samples: [Float]) -> [Float] {
        let padded = vDSP.multiply(samples, window[..<samples.count]) + [Float](repeating: 0, count: size - samples.count)
        let (real, imaginary) = transform.transform(real: padded, imaginary: [Float](repeating: 0, count: size))
        // Scaled so the padding does not raise the level.
        let scale = 1 / Float(size)
        return ranges.map { range in
            let power = range.reduce(Float(0)) { $0 + real[$1] * real[$1] + imaginary[$1] * imaginary[$1] }
            return 10 * log10(power * scale + 1e-9)
        }
    }
}
