import AVFAudio
import Foundation
import Testing
@testable import FeedbackCore

private let rate = 16_000.0
private let floatFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
private let int16Format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false)!

/// A repeatable source of randomness.
private struct Noise {
    var state: UInt64
    mutating func next() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
    }
}

/// Noise that starts and stops at syllable rate, with a tilt that drifts, at about `level` dBFS.
private func voice(seconds: Double, level: Double, seed: UInt64) -> [Float] {
    var noise = Noise(state: seed), gain: Float = 0, target: Float = 1, low: Float = 0, tilt: Float = 0.5
    let scale = Float(pow(10, level / 20)) * 2.4
    return (0..<Int(seconds * rate)).map { i in
        if i % 2400 == 0 { target = noise.next() > -0.3 ? 0.4 + 0.6 * abs(noise.next()) : 0.02; tilt = 0.2 + 0.6 * abs(noise.next()) }
        gain += (target - gain) * 0.01
        let white = noise.next()
        low += (white - low) * 0.25
        return (low * tilt * 2 + white * (1 - tilt)) * gain * scale
    }
}

/// What a microphone hears of a loudspeaker: late, smeared, distorted and `coupling` dB down.
private func echo(_ played: [Float], coupling: Double, delay: Double = 0.03) -> [Float] {
    let g = Float(pow(10, coupling / 20)), d = Int(delay * rate)
    var smear: Float = 0
    return played.indices.map { i in
        let x = i >= d ? played[i - d] : 0, late = i >= d + 400 ? played[i - d - 400] : 0
        smear += (x - smear) * 0.6
        return tanh((0.6 * smear + 0.5 * x + 0.3 * late) * 3) / 3 * g
    }
}
private func mix(_ parts: [Float]...) -> [Float] {
    (0..<parts.map(\.count).max()!).map { i in parts.reduce(0) { $0 + (i < $1.count ? $1[i] : 0) } }
}
private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * rate)) }

private func chunks(_ samples: [Float], _ channel: Channel, size: Int, format: AVAudioFormat = floatFormat) -> [AudioChunk] {
    stride(from: 0, to: samples.count, by: size).map { start in
        let part = samples[start..<min(samples.count, start + size)]
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(part.count))!
        buffer.frameLength = AVAudioFrameCount(part.count)
        for (i, x) in part.enumerated() {
            if let data = buffer.floatChannelData { data[0][i] = x } else { buffer.int16ChannelData![0][i] = Int16(max(-1, min(1, x)) * 32767) }
        }
        return AudioChunk(channel: channel, buffer: buffer, hostTime: UInt64(start))
    }
}
private func samples(_ chunks: [AudioChunk]) -> [Float] {
    chunks.flatMap { chunk in (0..<Int(chunk.buffer.frameLength)).map { i in
        chunk.buffer.floatChannelData.map { $0[0][i] } ?? Float(chunk.buffer.int16ChannelData![0][i]) / 32767
    } }
}

/// Runs both sides through a gate in time order; one host tick is one sample.
private func gated(microphone: [Float], played: [Float]?, format: AVAudioFormat = floatFormat) -> [Float] {
    let gate = EchoGate(secondsPerHostTick: 1 / rate)
    let events = (chunks(microphone, .me, size: 1365, format: format) + (played.map { chunks($0, .them, size: 160, format: format) } ?? []))
        .sorted { $0.hostTime + UInt64($0.buffer.frameLength) < $1.hostTime + UInt64($1.buffer.frameLength) }
    var out: [AudioChunk] = []
    for chunk in events {
        if chunk.channel == .them { gate.reference(chunk) } else { out += gate.microphone(chunk).map(\.chunk) }
    }
    return samples(out + gate.flush().map(\.chunk))
}
/// Energy of `a` as a fraction of the energy of `b`, over a stretch in seconds.
private func share(_ a: [Float], of b: [Float], _ range: Range<Double>) -> Double {
    let r = Int(range.lowerBound * rate)..<Int(range.upperBound * rate)
    let energy = { (x: [Float]) in x[r].reduce(0.0) { $0 + Double($1 * $1) } }
    return energy(a) / energy(b)
}

/// Serialized: the signals are long, and running them side by side starves tests that time things.
@Suite(.serialized) struct EchoGateTests {

@Test(arguments: [-5.0, 0, -16])
func theOtherSideComingOutOfTheSpeakersIsRemovedFromTheMicrophone(coupling: Double) {
    let played = voice(seconds: 20, level: -23, seed: 1)
    let heard = echo(played, coupling: coupling)
    let out = gated(microphone: heard, played: played)
    #expect(out.count == heard.count)
    #expect(share(out, of: heard, 0..<20) < 0.03)
}

@Test func theMicrophoneIsUntouchedWhileNobodyElseSpeaks() {
    let played = voice(seconds: 10, level: -23, seed: 1) + silence(10)
    let near = silence(11) + voice(seconds: 9, level: -22, seed: 2)
    let heard = mix(near, echo(played, coupling: -5))
    let out = gated(microphone: heard, played: played)
    #expect(out[Int(11 * rate)...].elementsEqual(heard[Int(11 * rate)...]))
    #expect(share(out, of: heard, 0..<10) < 0.03)
}

@Test(arguments: [[Float]?.none, silence(20)])
func withNothingPlayingTheMicrophonePassesThroughWhole(played: [Float]?) {
    let heard = voice(seconds: 20, level: -35, seed: 3)
    #expect(gated(microphone: heard, played: played) == heard)
}

@Test func speakingOverTheOtherSideIsKept() {
    let played = voice(seconds: 24, level: -25, seed: 1)
    let near = silence(12) + voice(seconds: 4, level: -18, seed: 2) + silence(8)
    let out = gated(microphone: mix(near, echo(played, coupling: -16)), played: played)
    #expect(share(out, of: near, 12..<16) > 0.9)
    #expect(share(out, of: played, 17..<24) < 0.01)
}

@Test func withHeadphonesSpeakingOverTheOtherSideIsKept() {
    let played = voice(seconds: 24, level: -23, seed: 1)
    let near = silence(12) + voice(seconds: 4, level: -28, seed: 2) + silence(8)
    let room = voice(seconds: 24, level: -75, seed: 4)
    let out = gated(microphone: mix(near, room), played: played)
    #expect(share(out, of: near, 12..<16) > 0.95)
}

@Test func aVolumeChangeIsLearned() {
    let played = voice(seconds: 40, level: -23, seed: 1)
    let quiet = echo(played, coupling: -16), loud = echo(played, coupling: -4)
    let heard = Array(quiet[..<Int(20 * rate)] + loud[Int(20 * rate)...])
    let out = gated(microphone: heard, played: played)
    #expect(share(out, of: heard, 1..<20) < 0.03)
    #expect(share(out, of: heard, 30..<40) < 0.03)
}

@Test(arguments: [0.0, 10])
func aMutedMicrophoneTeachesNothingAboutTheEcho(mutedFrom: Double) {
    let played = voice(seconds: 30, level: -23, seed: 1)
    var heard = echo(played, coupling: -5)
    let muted = Int(mutedFrom * rate)..<Int((mutedFrom + 12) * rate)
    heard.replaceSubrange(muted, with: silence(12))
    let out = gated(microphone: heard, played: played)
    #expect(share(out, of: heard, (mutedFrom + 12)..<(mutedFrom + 18)) < 0.03)
}

@Test func theRecognisersIntegerFormatWorksToo() {
    let played = voice(seconds: 15, level: -23, seed: 1)
    let heard = mix(echo(played, coupling: -5), silence(17))
    let out = gated(microphone: heard, played: played, format: int16Format)
    #expect(out.count == heard.count)
    #expect(share(out, of: heard, 0..<15) < 0.03)
}

@Test func mutedStretchesAreMarkedAndTimesAreKept() {
    let played = voice(seconds: 10, level: -23, seed: 1)
    let gate = EchoGate(secondsPerHostTick: 1 / rate)
    chunks(played, .them, size: 160).forEach { gate.reference($0) }
    var out = chunks(echo(played, coupling: -5), .me, size: 1365).flatMap { gate.microphone($0) }
    out += gate.flush()
    #expect(Double(out.filter(\.muted).count) > 0.9 * Double(out.count))
    var next: UInt64 = 0
    for part in out {
        #expect(abs(Int64(part.chunk.hostTime) - Int64(next)) <= 1)
        next = part.chunk.hostTime + UInt64(part.chunk.buffer.frameLength)
    }
}

@Test func onlyTheMeetingAppIsTapped() {
    // A mixer that plays the microphone back would put the person's own voice among the others.
    let processes: [(String?, Int)] = [("com.example.mixer", 1), ("com.microsoft.teams2", 2), ("com.microsoft.teams2.modulehost", 3),
                                       ("com.microsoft.teams2x", 4), (nil, 5)]
    #expect(MeetingRule().processesToTap(processes) == [2, 3])
}

}
