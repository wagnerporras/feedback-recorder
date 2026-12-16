import Foundation
import Testing
@testable import FeedbackCore

private let rule = MeetingRule(startAfter: 5, endAfter: 20, holdLimit: 600, maximumDuration: 4 * 3600)
private let talking = MeetingSignal(microphone: true, speaker: true, powerAssertion: true)
private let idle = MeetingSignal()

/// Feeds one sample a second over `range`, returning the detector's call after each.
private func run(_ detector: inout MeetingDetector, _ signal: MeetingSignal?, _ range: ClosedRange<Int>) -> [Int?] {
    range.map { second in
        detector.observe(signal, at: TimeInterval(second))
        return detector.call?.id
    }
}

@Test func onlyTeamsProcessesCountAsACall() {
    let others = [
        ProcessAudio(bundleID: "com.example.mixer", input: true, output: true),
        ProcessAudio(bundleID: "com.microsoft.teams", input: true, output: true),
        ProcessAudio(bundleID: "com.microsoft.teams2.helper", input: false, output: false),
        ProcessAudio(bundleID: nil, input: true, output: true),
    ]
    #expect(MeetingSignal(processes: others, powerAssertion: false, rule: rule) == idle)
    let audio = ProcessAudio(bundleID: "com.microsoft.teams2.modulehost", input: true, output: false)
    #expect(MeetingSignal(processes: others + [audio], powerAssertion: false, rule: rule) == MeetingSignal(microphone: true))
    let main = ProcessAudio(bundleID: "com.microsoft.teams2", input: false, output: true)
    #expect(MeetingSignal(processes: [main], powerAssertion: true, rule: rule) == MeetingSignal(speaker: true, powerAssertion: true))
}

@Test func aCallBeginsOnlyAfterTheMicrophoneHasBeenInUseLongEnough() {
    var detector = MeetingDetector(rule: rule)
    #expect(run(&detector, talking, 0...4).allSatisfy { $0 == nil })
    #expect(run(&detector, talking, 5...5) == [1])
}

@Test func waitingToJoinIsNotACallUntilTeamsKeepsTheMacAwake() {
    // The shape of a real call: audio opens 7 s before the join, and the speaker outlasts the call by 11 s.
    var detector = MeetingDetector(rule: rule)
    #expect(run(&detector, MeetingSignal(microphone: true, speaker: true), 0...6).allSatisfy { $0 == nil })
    #expect(run(&detector, talking, 7...11).allSatisfy { $0 == nil })
    #expect(run(&detector, talking, 12...67).allSatisfy { $0 == 1 })
    #expect(run(&detector, MeetingSignal(speaker: true), 68...78).allSatisfy { $0 == 1 })
    #expect(run(&detector, idle, 79...98).allSatisfy { $0 == 1 })
    #expect(run(&detector, idle, 99...99) == [nil])
    #expect(detector.lastEndedAt == 79)
}

@Test func theMicrophoneAloneBeginsACallOnlyAfterTheLongerWait() {
    var detector = MeetingDetector(rule: rule)
    #expect(run(&detector, MeetingSignal(microphone: true), 0...59).allSatisfy { $0 == nil })
    #expect(run(&detector, MeetingSignal(microphone: true), 60...60) == [1])
}

@Test func aPowerAssertionMustLastAsLongAsTheMicrophoneToBeginACall() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...3)
    _ = run(&detector, MeetingSignal(microphone: true), 4...4)
    #expect(run(&detector, talking, 5...9).allSatisfy { $0 == nil })
    #expect(run(&detector, talking, 10...10) == [1])
}

@Test func aMicrophoneBlipIsNotACall() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...3)
    _ = run(&detector, idle, 4...4)
    #expect(run(&detector, talking, 5...9).allSatisfy { $0 == nil })
    #expect(run(&detector, talking, 10...10) == [1])
}

@Test func aRingingCallDoesNotBegin() {
    var detector = MeetingDetector(rule: rule)
    #expect(run(&detector, MeetingSignal(speaker: true, powerAssertion: true), 0...120).allSatisfy { $0 == nil })
}

@Test func aCallEndsAfterEverythingHasBeenQuietAndReportsWhenItWentQuiet() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    #expect(run(&detector, idle, 61...80).allSatisfy { $0 == 1 })
    #expect(run(&detector, idle, 81...81) == [nil])
    #expect(detector.lastEndedAt == 61)
}

@Test func aDeviceChangeDoesNotEndTheCall() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    _ = run(&detector, idle, 61...75)
    #expect(run(&detector, talking, 76...200).allSatisfy { $0 == 1 })
}

@Test(arguments: [MeetingSignal(speaker: true), MeetingSignal(powerAssertion: true)])
func aHoldKeepsTheCallUntilTheHoldLimit(held: MeetingSignal) {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    #expect(run(&detector, held, 61...660).allSatisfy { $0 == 1 })
    #expect(run(&detector, held, 661...661) == [nil])
    #expect(detector.lastEndedAt == 61)
}

@Test func resumingFromHoldStartsTheHoldLimitAfresh() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    _ = run(&detector, MeetingSignal(speaker: true), 61...600)
    _ = run(&detector, talking, 601...602)
    #expect(run(&detector, MeetingSignal(speaker: true), 603...1200).allSatisfy { $0 == 1 })
}

@Test func twoCallsInARowHaveDifferentIdentities() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    _ = run(&detector, idle, 61...81)
    _ = run(&detector, talking, 82...87)
    #expect(detector.call?.id == 2)
}

@Test func aSleepLongerThanTheEndDelayEndsTheCallAtTheLastSampleBeforeIt() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    detector.observe(talking, at: 4000)
    #expect(detector.call == nil)
    #expect(detector.lastEndedAt == 60)
    #expect(run(&detector, talking, 4001...4005).last == 2)
}

@Test func aShortSleepKeepsTheCall() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    #expect(run(&detector, talking, 75...80).allSatisfy { $0 == 1 })
}

@Test func anUnreadableSampleIsNeitherACallNorItsEnd() {
    var detector = MeetingDetector(rule: rule)
    #expect(run(&detector, nil, 0...30).allSatisfy { $0 == nil })
    _ = run(&detector, talking, 31...60)
    #expect(run(&detector, nil, 61...75).allSatisfy { $0 == 1 })
    #expect(run(&detector, talking, 76...80).allSatisfy { $0 == 1 })
    // Unreadable for longer than a call may be quiet: nothing shows it is still going.
    #expect(run(&detector, nil, 81...101).last == .some(nil))
    #expect(detector.lastEndedAt == 80)
}

@Test func aSleepWhileOnlyTheSpeakerIsInUseEndsTheCallAtTheSleep() {
    var detector = MeetingDetector(rule: rule)
    _ = run(&detector, talking, 0...60)
    _ = run(&detector, MeetingSignal(speaker: true), 61...300)
    detector.observe(idle, at: 4000)
    #expect(detector.lastEndedAt == 300)
}
