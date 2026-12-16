import Foundation
import Testing
@testable import FeedbackCore

private let talking = MeetingSignal(microphone: true, speaker: true, powerAssertion: true)
private let idle = MeetingSignal()

/// Stands in for the app: performs each action the way the recorder would and keeps a log.
private struct Simulation {
    var automation = MeetingAutomation(rule: MeetingRule(startAfter: 5, endAfter: 20, holdLimit: 600, maximumDuration: 3600))
    var recorder = MeetingAutomation.Recorder.idle
    var enabled = true
    var now = 0
    var log: [String] = []
    /// When false, actions are logged but the recorder's state is left for the test to move.
    var performs = true

    mutating func run(_ signal: MeetingSignal?, seconds: Int) {
        for _ in 0..<seconds {
            now += 1
            switch automation.tick(signal, at: TimeInterval(now), enabled: enabled, recorder: recorder) {
            case .start:
                log.append("start@\(now)")
                if performs { recorder = .automatic }
            case .stop(let reason, let ago):
                log.append("stop \(reason.rawValue)@\(now - Int(ago))")
                if performs { recorder = .idle; automation.recordingStopped(reason: reason, automatic: true) }
            case nil: break
            }
        }
    }
    mutating func stopByHand() {
        automation.declineCall(automatic: recorder == .automatic)
        automation.recordingStopped(reason: .user, automatic: recorder == .automatic)
        recorder = .idle
    }
}

@Test func recordsACallFromStartToEnd() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.run(idle, seconds: 60)
    #expect(s.log == ["start@6", "stop callEnded@61"])
}

@Test func doesNothingWhileSwitchedOff() {
    var s = Simulation(); s.enabled = false
    s.run(talking, seconds: 60)
    #expect(s.log.isEmpty)
}

@Test func switchingOffMidCallStillStopsTheSessionAtTheEndOfTheCall() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.enabled = false
    s.run(talking, seconds: 60); s.run(idle, seconds: 60)
    #expect(s.log == ["start@6", "stop callEnded@121"])
}

@Test func twoCallsInARowGiveOneSessionEach() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.run(idle, seconds: 25); s.run(talking, seconds: 60); s.run(idle, seconds: 25)
    #expect(s.log == ["start@6", "stop callEnded@61", "start@91", "stop callEnded@146"])
}

@Test func aManualRecordingIsLeftAlone() {
    var s = Simulation(); s.recorder = .manual
    s.run(talking, seconds: 4000); s.run(idle, seconds: 60)
    #expect(s.log.isEmpty)
}

@Test func stoppingByHandHoldsForThatCallOnly() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.stopByHand()
    s.run(talking, seconds: 600); s.run(idle, seconds: 25)
    #expect(s.log == ["start@6"])
    s.run(talking, seconds: 10)
    #expect(s.log.count == 2)
}

@Test func stoppingAManualRecordingByHandDuringACallAlsoHoldsForThatCall() {
    var s = Simulation(); s.recorder = .manual
    s.run(talking, seconds: 60); s.stopByHand()
    s.run(talking, seconds: 60)
    #expect(s.log.isEmpty)
}

@Test func stoppingAManualRecordingOutsideACallHoldsForNothing() {
    var s = Simulation(); s.recorder = .manual
    s.run(idle, seconds: 60); s.stopByHand()
    s.run(talking, seconds: 10)
    #expect(s.log.count == 1)
}

@Test func anErrorDoesNotRestartTheSameCall() {
    var s = Simulation()
    s.run(talking, seconds: 60)
    s.automation.recordingStopped(reason: .error, automatic: true); s.recorder = .idle
    s.run(talking, seconds: 60)
    #expect(s.log == ["start@6"])
}

@Test func aFailedStartIsNotRetriedForTheSameCall() {
    var s = Simulation(); s.performs = false
    s.run(talking, seconds: 6)
    s.automation.startFailed()
    s.run(talking, seconds: 60); s.run(idle, seconds: 25); s.run(talking, seconds: 6)
    #expect(s.log == ["start@6", "start@97"])
}

@Test func aBusyRecorderIsAskedAgainWhenItIsFree() {
    // The app launched with a call already on, or the previous session still finalizing.
    var s = Simulation(); s.recorder = .unavailable
    s.run(talking, seconds: 60)
    #expect(s.log.isEmpty)
    s.recorder = .idle
    s.run(talking, seconds: 1)
    #expect(s.log == ["start@61"])
}

@Test func aCallThatEndsWhileTheSessionIsStartingIsStoppedOnceItHasStarted() {
    var s = Simulation(); s.performs = false
    s.run(talking, seconds: 6); s.recorder = .unavailable
    s.run(idle, seconds: 30)
    #expect(s.log == ["start@6"])
    s.recorder = .automatic
    s.run(idle, seconds: 1)
    #expect(s.log == ["start@6", "stop callEnded@7"])
}

@Test func aSessionIsNotCarriedIntoTheNextCall() {
    var s = Simulation(); s.performs = false
    s.run(talking, seconds: 6); s.recorder = .unavailable
    s.run(idle, seconds: 25); s.run(talking, seconds: 10)
    s.recorder = .automatic; s.performs = true
    s.run(talking, seconds: 2)
    #expect(s.log == ["start@6", "stop callEnded@7", "start@43"])
}

@Test func theSafetyLimitStopsTheSessionAndDoesNotStartAnother() {
    var s = Simulation()
    s.run(talking, seconds: 8000)
    #expect(s.log == ["start@6", "stop timeLimit@3606"])
}

@Test func aLongSleepEndsTheSessionWhereTheMacFellAsleep() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.now += 7200
    s.run(talking, seconds: 10)
    #expect(s.log == ["start@6", "stop callEnded@60", "start@7266"])
}

@Test func anErrorWhileTheNextCallIsAlreadyOnDoesNotHoldForTheNextCall() {
    var s = Simulation(); s.performs = false
    s.run(talking, seconds: 6); s.recorder = .unavailable
    s.run(idle, seconds: 25); s.run(talking, seconds: 10)
    s.automation.recordingStopped(reason: .error, automatic: true); s.recorder = .idle
    s.run(talking, seconds: 1)
    #expect(s.log == ["start@6", "start@42"])
}

@Test(arguments: [true, false])
func stoppingByHandHoldsForTheCallAtThatMomentNotTheOneOnWhenFinalizingEnds(automatic: Bool) {
    var s = Simulation(); s.performs = false
    if !automatic { s.recorder = .manual }
    s.run(talking, seconds: 60)
    if automatic { s.recorder = .automatic }
    s.automation.declineCall(automatic: automatic)
    s.run(idle, seconds: 25); s.run(talking, seconds: 10)      // the next call begins while this one finalizes
    s.automation.recordingStopped(reason: .user, automatic: automatic); s.recorder = .idle
    s.run(talking, seconds: 1)
    #expect(s.log.last == "start@96")
}

@Test func decliningAFinishedCallsRecordingDoesNotForgetAnEarlierDecline() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.stopByHand()
    s.automation.declineCall(automatic: false)
    s.run(talking, seconds: 60)
    #expect(s.log == ["start@6"])
}

@Test func aDeclinedCallStaysDeclinedWhenItResumesAfterASleep() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.stopByHand()
    s.now += 600
    s.run(idle, seconds: 10); s.run(talking, seconds: 60); s.run(idle, seconds: 25)
    #expect(s.log == ["start@6"])
    s.run(talking, seconds: 10)                                 // a later call is recorded
    #expect(s.log.count == 2)
}

@Test func aCallLongAfterASleepIsRecordedAlthoughTheOneBeforeItWasDeclined() {
    var s = Simulation()
    s.run(talking, seconds: 60); s.stopByHand()
    s.now += 600
    s.run(idle, seconds: 90); s.run(talking, seconds: 10)
    #expect(s.log.count == 2)
}

@Test func aCallAlreadyOnAtLaunchCanBeDeclinedBeforeItIsRecognised() {
    var s = Simulation()
    s.run(talking, seconds: 2)
    s.automation.declineOngoingCall(at: TimeInterval(s.now))
    s.run(talking, seconds: 600); s.run(idle, seconds: 25)
    #expect(s.log.isEmpty)
    s.run(talking, seconds: 10)
    #expect(s.log.count == 1)
}

@Test func aCallDeclinedAtLaunchStaysDeclinedWhenOnlyTheMicrophoneShowsIt() {
    var s = Simulation()
    s.automation.declineOngoingCall(at: 0)
    s.run(MeetingSignal(microphone: true), seconds: 5)
    s.run(MeetingSignal(microphone: true), seconds: 600)
    #expect(s.log.isEmpty)
}

@Test func aCallDeclinedAtLaunchIsDatedFromItsMicrophoneNotFromWhenItWasRecognised() {
    var s = Simulation()
    s.automation.declineOngoingCall(at: 0)
    s.run(idle, seconds: 30)
    s.run(MeetingSignal(microphone: true), seconds: 600)
    #expect(s.log.isEmpty)
}
