import AVFAudio
import Foundation
import Testing
@testable import FeedbackCore

private let speakers = OutputConfiguration(deviceUID: "speakers", sampleRate: 48_000)
private let headset = OutputConfiguration(deviceUID: "headset", sampleRate: 48_000)

@Test func aSteadyOutputIsLeftAlone() {
    var policy = SystemAudioReconnect()
    policy.built(speakers)
    for t in 0..<100 {
        #expect(policy.check(output: speakers, secondsSinceBuffer: 0.1, uptime: Double(t), continuous: Double(t)) == nil)
    }
}

@Test func aChangedOutputOrRateReconnects() {
    var policy = SystemAudioReconnect()
    policy.built(speakers)
    #expect(policy.check(output: headset, secondsSinceBuffer: 0, uptime: 1, continuous: 1) == .outputChanged)
    policy.built(headset)
    #expect(policy.check(output: headset, secondsSinceBuffer: 0, uptime: 2, continuous: 2) == nil)
    let narrow = OutputConfiguration(deviceUID: "headset", sampleRate: 16_000)
    #expect(policy.check(output: narrow, secondsSinceBuffer: 0, uptime: 3, continuous: 3) == .outputChanged)
}

@Test func wakingReconnectsEvenWhenNothingElseChanged() {
    var policy = SystemAudioReconnect()
    policy.built(speakers)
    _ = policy.check(output: speakers, secondsSinceBuffer: 0, uptime: 10, continuous: 10)
    #expect(policy.check(output: speakers, secondsSinceBuffer: 0, uptime: 11, continuous: 26) == .woke)
    policy.built(speakers)
    #expect(policy.check(output: speakers, secondsSinceBuffer: 0, uptime: 12, continuous: 27) == nil)
}

@Test func aStalledTapReconnectsAndBacksOffWhileItStaysSilent() {
    var policy = SystemAudioReconnect()
    policy.built(speakers)
    var attempts: [Int] = []
    for t in 0..<60 where policy.check(output: speakers, secondsSinceBuffer: Double(t), uptime: Double(t), continuous: Double(t), playing: true) == .stalled {
        attempts.append(t)
        policy.built(speakers)
    }
    #expect(attempts == [5, 7, 11, 19, 35])
}

@Test func silenceIsNotAStallWhileNothingIsPlaying() {
    var policy = SystemAudioReconnect()
    policy.built(speakers)
    #expect(policy.check(output: speakers, secondsSinceBuffer: 60, uptime: 60, continuous: 60, playing: false) == nil)
    // Playback has only just begun, so the tap has had no time to deliver any of it yet.
    #expect(policy.check(output: speakers, secondsSinceBuffer: 61, uptime: 61, continuous: 61, playing: true) == nil)
    #expect(policy.check(output: speakers, secondsSinceBuffer: 66, uptime: 66, continuous: 66, playing: true) == .stalled)
}

@Test func aFailedReconnectIsRetriedWithGrowingDelaysUntilItWorks() {
    var policy = SystemAudioReconnect()
    policy.built(speakers)
    var attempts: [Int] = []
    for t in 1..<20 where policy.check(output: headset, secondsSinceBuffer: 0, uptime: Double(t), continuous: Double(t)) != nil {
        attempts.append(t)
        policy.failed()
    }
    #expect(attempts == [1, 3, 7, 15])
    policy.built(headset)
    #expect(policy.check(output: headset, secondsSinceBuffer: 0.1, uptime: 31, continuous: 31) == nil)
    // Audio flowed again, so the next change is acted on at once.
    #expect(policy.check(output: speakers, secondsSinceBuffer: 0, uptime: 32, continuous: 32) == .outputChanged)
}

@Test func withNoOutputDeviceThereIsNothingToReconnectTo() {
    var policy = SystemAudioReconnect()
    policy.built(speakers)
    #expect(policy.check(output: nil, secondsSinceBuffer: 60, uptime: 60, continuous: 60) == nil)
}

@Test func aGapIsFilledWithSilenceOfTheSameLengthAndPace() throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let chunks = SilencePadding.chunks(channel: .them, format: format, from: 100, to: 112, secondsPerHostTick: 0.1)
    #expect(chunks.map(\.hostTime) == [100, 110])
    #expect(chunks.map(\.buffer.frameLength) == [16_000, 3_200])
    for chunk in chunks { #expect(AudioLevel.rmsDBFS(chunk.buffer) < -100) }
}

@Test func paddingIsBoundedAndIgnoresGapsTooSmallToMatter() {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    #expect(SilencePadding.chunks(channel: .them, format: format, from: 100, to: 100, secondsPerHostTick: 1).isEmpty)
    #expect(SilencePadding.chunks(channel: .them, format: format, from: 100, to: 120, secondsPerHostTick: 0.01).isEmpty)
    #expect(SilencePadding.chunks(channel: .them, format: format, from: 100, to: 90, secondsPerHostTick: 1).isEmpty)
    #expect(SilencePadding.chunks(channel: .them, format: format, from: 0, to: 100_000, secondsPerHostTick: 1).count == SilencePadding.maximumSeconds)
}

@Test func aChangeInTheTappedProcessesReconnects() {
    var policy = SystemAudioReconnect()
    policy.built(OutputConfiguration(deviceUID: "speakers", sampleRate: 48_000, tapped: [1, 2]))
    let more = OutputConfiguration(deviceUID: "speakers", sampleRate: 48_000, tapped: [1, 2, 3])
    #expect(policy.check(output: more, secondsSinceBuffer: 0, uptime: 1, continuous: 1) == .processesChanged)
    policy.built(more)
    let both = OutputConfiguration(deviceUID: "headset", sampleRate: 48_000, tapped: [1])
    #expect(policy.check(output: both, secondsSinceBuffer: 0, uptime: 10, continuous: 10) == .outputChanged)
}
