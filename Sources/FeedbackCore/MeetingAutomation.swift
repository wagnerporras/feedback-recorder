import Foundation

/// Decides when to start and stop automatic recordings.
///
/// Each tick compares the call in progress with what the recorder is doing now, so a call that
/// changes while the recorder is starting or finalizing is settled on a later tick.
public struct MeetingAutomation: Sendable {
    public enum Recorder: Sendable, Equatable {
        case idle
        /// Starting, finalizing, quitting, or not set up yet.
        case unavailable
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
    /// The call that must not be recorded again.
    private var declined: Int?

    public init(rule: MeetingRule = MeetingRule()) { detector = MeetingDetector(rule: rule) }

    public mutating func tick(_ signal: MeetingSignal?, at time: TimeInterval, enabled: Bool, recorder: Recorder) -> Action? {
        detector.observe(signal, at: time)
        let call = detector.call?.id
        switch recorder {
        case .unavailable, .manual:
            return nil
        case .idle:
            guard enabled, let call, call != declined else { return nil }
            session = (call, time)
            return .start
        case .automatic:
            guard let session else { return nil }
            if call != session.call {
                return .stop(.callEnded, secondsAgo: max(0, time - (detector.lastEndedAt ?? time)))
            }
            if time - session.startedAt >= detector.rule.maximumDuration {
                declined = call
                return .stop(.timeLimit, secondsAgo: 0)
            }
            return nil
        }
    }

    /// Reports a finished session of either kind. Stopping by hand, or an automatic session that
    /// failed, holds for the call it was about.
    public mutating func recordingStopped(reason: StopReason, automatic: Bool) {
        if reason == .user {
            declined = detector.call?.id ?? declined
        } else if automatic, reason == .error {
            declined = session?.call ?? declined
        }
        if automatic { session = nil }
    }

    public mutating func startFailed() {
        declined = session?.call ?? declined
        session = nil
    }
}
