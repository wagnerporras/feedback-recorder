import Foundation

/// Every threshold that decides what counts as a Teams call.
public struct MeetingRule: Sendable, Equatable {
    public var bundleID = "com.microsoft.teams2"
    /// How long Teams must use the microphone and hold a power assertion before a call is taken to
    /// have begun. Teams opens the microphone on the screen before joining, without the assertion.
    public var startAfter: TimeInterval
    /// How long the microphone alone must be in use to begin a call, for calls without an assertion.
    public var startAfterMicrophoneAlone: TimeInterval = 60
    /// How long Teams must use neither microphone nor speaker, and hold no power assertion, before
    /// the call is taken to have ended. Covers a device change.
    public var endAfter: TimeInterval
    /// How long a call may go on without the microphone while something else says it is still there,
    /// such as a call on hold.
    public var holdLimit: TimeInterval
    /// How soon after a sleep or a launch a call must begin to be taken for the one before it. Only
    /// used to keep a declined call declined.
    public var resumeWindow: TimeInterval = 60
    /// The longest an automatic recording may run.
    public var maximumDuration: TimeInterval

    public init(startAfter: TimeInterval = 5, endAfter: TimeInterval = 20, holdLimit: TimeInterval = 3600,
                maximumDuration: TimeInterval = 4 * 3600) {
        self.startAfter = startAfter; self.endAfter = endAfter
        self.holdLimit = holdLimit; self.maximumDuration = maximumDuration
    }

    public func owns(_ candidate: String?) -> Bool {
        guard let candidate else { return false }
        return candidate == bundleID || candidate.hasPrefix(bundleID + ".")
    }

    /// The Core Audio objects whose output is the other side of the call.
    public func processesToTap<ID>(_ processes: [(bundleID: String?, object: ID)]) -> [ID] {
        processes.filter { owns($0.bundleID) }.map(\.object)
    }
    func continues(_ signal: MeetingSignal) -> Bool { signal.microphone || signal.speaker || signal.powerAssertion }
}

/// One process as Core Audio reports it.
public struct ProcessAudio: Sendable, Equatable {
    public var bundleID: String?
    public var input: Bool
    public var output: Bool
    public init(bundleID: String?, input: Bool, output: Bool) {
        self.bundleID = bundleID; self.input = input; self.output = output
    }
}

/// What Teams, and only Teams, is using at one moment.
public struct MeetingSignal: Sendable, Equatable {
    public var microphone: Bool
    public var speaker: Bool
    public var powerAssertion: Bool
    public init(microphone: Bool = false, speaker: Bool = false, powerAssertion: Bool = false) {
        self.microphone = microphone; self.speaker = speaker; self.powerAssertion = powerAssertion
    }
    public init(processes: [ProcessAudio], powerAssertion: Bool, rule: MeetingRule) {
        let teams = processes.filter { rule.owns($0.bundleID) }
        self.init(microphone: teams.contains(where: \.input), speaker: teams.contains(where: \.output), powerAssertion: powerAssertion)
    }
}

/// Turns samples into calls. Times are seconds on a clock that keeps counting while the Mac sleeps.
public struct MeetingDetector: Sendable {
    public struct Call: Sendable, Equatable {
        public let id: Int
        /// When the microphone came into use.
        public let begunAt: TimeInterval
    }

    private enum State: Sendable {
        case idle
        case beginning(microphoneSince: TimeInterval, assertionSince: TimeInterval?)
        case inCall(Call, microphoneOffSince: TimeInterval?, quietSince: TimeInterval?)
    }

    public let rule: MeetingRule
    private var state = State.idle
    private var lastSampleAt: TimeInterval?
    private var nextID = 1
    /// When the most recently ended call was last known to be going on. A call that reached the hold
    /// limit counts as over since it released the microphone.
    public private(set) var lastEndedAt: TimeInterval?
    public private(set) var lastEndedBySleep = false

    public init(rule: MeetingRule) { self.rule = rule }

    public var call: Call? {
        if case .inCall(let call, _, _) = state { return call }
        return nil
    }

    /// `nil` means the state could not be read; it changes nothing by itself.
    public mutating func observe(_ signal: MeetingSignal?, at time: TimeInterval) {
        // Samples stop while the Mac sleeps. A call cannot have continued through a long gap.
        if let last = lastSampleAt, time - last > rule.endAfter {
            if case .inCall(_, _, let quietSince) = state {
                lastEndedAt = quietSince ?? last
                lastEndedBySleep = true
            }
            state = .idle
        }
        guard let signal else { return }
        lastSampleAt = time

        switch state {
        case .idle:
            if signal.microphone { state = .beginning(microphoneSince: time, assertionSince: signal.powerAssertion ? time : nil) }
        case .beginning(let microphoneSince, let previousAssertion):
            let assertionSince = signal.powerAssertion ? previousAssertion ?? time : nil
            if !signal.microphone {
                state = .idle
            } else if assertionSince.map({ time - $0 >= rule.startAfter }) == true
                        || time - microphoneSince >= rule.startAfterMicrophoneAlone {
                state = .inCall(Call(id: nextID, begunAt: microphoneSince), microphoneOffSince: nil, quietSince: nil)
                nextID += 1
            } else {
                state = .beginning(microphoneSince: microphoneSince, assertionSince: assertionSince)
            }
        case .inCall(let call, let microphoneOffSince, let quietSince):
            let off = signal.microphone ? nil : microphoneOffSince ?? time
            let quiet = rule.continues(signal) ? nil : quietSince ?? time
            if let quiet, time - quiet >= rule.endAfter {
                lastEndedAt = quiet
                lastEndedBySleep = false
                state = .idle
            } else if let off, time - off >= rule.holdLimit {
                lastEndedAt = off
                lastEndedBySleep = false
                state = .idle
            } else {
                state = .inCall(call, microphoneOffSince: off, quietSince: quiet)
            }
        }
    }
}
