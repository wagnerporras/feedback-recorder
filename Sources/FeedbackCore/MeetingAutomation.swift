import Foundation

/// Decides when to start and stop automatic recordings.
///
/// Each tick compares the call in progress with what the recorder is doing now, so a call that
/// changes while the recorder is starting or finalizing is settled on a later tick.
public struct MeetingAutomation: Sendable {
    public enum Recorder: Sendable, Equatable {
        case idle
        /// Starting, quitting, or not set up yet.
        case unavailable
        /// Recording or finalizing a session of this kind.
        case manual
        case automatic
    }

    public enum Action: Sendable, Equatable {
        case start
        /// `secondsAgo` is how long before now the recording really ended.
        case stop(StopReason, secondsAgo: TimeInterval)
    }

    private var detector: MeetingDetector
    /// The call the automatic session belongs to, and when that session was asked for.
    private var session: (call: Int, startedAt: TimeInterval)?
    /// Calls that must not be recorded, or recorded again.
    private var declined: Set<Int> = []
    /// A call that begins by this time is the declined one carrying on.
    private var declineCallsBegunBy: TimeInterval?

    public init(rule: MeetingRule = MeetingRule()) { detector = MeetingDetector(rule: rule) }

    public mutating func tick(_ signal: MeetingSignal?, at time: TimeInterval, enabled: Bool, recorder: Recorder) -> Action? {
        let previous = detector.call?.id
        detector.observe(signal, at: time)
        let call = detector.call?.id
        if let previous, call != previous, detector.lastEndedBySleep, declined.contains(previous) {
            declineCallsBegunBy = time + detector.rule.resumeWindow
        }
        if let begun = detector.call, begun.id != previous, let limit = declineCallsBegunBy {
            if begun.begunAt <= limit { declined.insert(begun.id) }
            declineCallsBegunBy = nil
        }
        switch recorder {
        case .unavailable, .manual:
            return nil
        case .idle:
            guard enabled, let call, !declined.contains(call) else { return nil }
            session = (call, time)
            return .start
        case .automatic:
            guard let session else { return nil }
            if call != session.call {
                return .stop(.callEnded, secondsAgo: max(0, time - (detector.lastEndedAt ?? time)))
            }
            if time - session.startedAt >= detector.rule.maximumDuration {
                declined.insert(session.call)
                return .stop(.timeLimit, secondsAgo: 0)
            }
            return nil
        }
    }

    /// Reports a finished session of either kind. An automatic session that failed is not tried
    /// again for its call.
    public mutating func recordingStopped(reason: StopReason, automatic: Bool) {
        if automatic, reason == .error, let session { declined.insert(session.call) }
        if automatic { session = nil }
    }

    /// The person stopped a recording by hand. Call this when they ask, not once it has stopped:
    /// finalizing can outlast the call.
    public mutating func declineCall(automatic: Bool) {
        if let call = automatic ? session?.call : detector.call?.id { declined.insert(call) }
    }

    /// Declines the call going on now, even if it has not been recognised yet.
    public mutating func declineOngoingCall(at time: TimeInterval) {
        if let call = detector.call?.id { declined.insert(call) }
        else { declineCallsBegunBy = time + detector.rule.resumeWindow }
    }

    public mutating func startFailed() {
        if let session { declined.insert(session.call) }
        session = nil
    }
}
