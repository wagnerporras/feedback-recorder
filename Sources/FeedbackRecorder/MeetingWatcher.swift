import AppKit
import CoreAudio
import Foundation
import IOKit.pwr_mgt
import FeedbackCore

/// Samples once a second whether Teams is using the microphone and speaker. Reads only flags that
/// macOS publishes about each process; no audio passes through here and no permission is needed.
final class MeetingWatcher: @unchecked Sendable {
    /// Seconds on a clock that keeps counting while the Mac sleeps.
    static func now() -> TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    private let rule: MeetingRule
    private let onSample: @MainActor (MeetingSignal?, TimeInterval) -> Void
    private let queue = DispatchQueue(label: "feedback-recorder.meeting-watcher")
    private var timer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    init(rule: MeetingRule, onSample: @escaping @MainActor (MeetingSignal?, TimeInterval) -> Void) {
        self.rule = rule; self.onSample = onSample
    }

    @MainActor func setRunning(_ running: Bool) {
        guard running != (timer != nil) else { return }
        guard running else {
            timer?.cancel(); timer = nil
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            return
        }
        // App Nap would stretch a background app's timer past the detection thresholds.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching for Teams calls")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [rule, onSample] in
            let signal = Self.sample(rule: rule), time = Self.now()
            // The main queue keeps samples in order; separate tasks would not.
            DispatchQueue.main.async { MainActor.assumeIsolated { onSample(signal, time) } }
        }
        self.timer = timer
        timer.resume()
    }

    private static func sample(rule: MeetingRule) -> MeetingSignal? {
        guard let objects = processObjects() else { return nil }
        // The app itself may hold the assertion without being an audio process.
        var pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: rule.bundleID).map(\.processIdentifier))
        var processes: [ProcessAudio] = []
        for object in objects {
            guard let bundleID = bundleID(of: object), rule.owns(bundleID) else { continue }
            // A process that quit since the list was read has no flags left, and is using nothing.
            processes.append(ProcessAudio(bundleID: bundleID,
                                          input: number(object, kAudioProcessPropertyIsRunningInput) == 1,
                                          output: number(object, kAudioProcessPropertyIsRunningOutput) == 1))
            if let pid = number(object, kAudioProcessPropertyPID) { pids.insert(pid_t(bitPattern: pid)) }
        }
        return MeetingSignal(processes: processes, powerAssertion: holdsPowerAssertion(pids), rule: rule)
    }

    /// Whether one of these processes itself keeps the display or the Mac awake.
    private static func holdsPowerAssertion(_ pids: Set<pid_t>) -> Bool {
        guard !pids.isEmpty else { return false }
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let byProcess = result?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        return byProcess.contains { pid, assertions in
            pids.contains(pid.int32Value) && assertions.contains { ($0[kIOPMAssertionLevelKey] as? Int ?? 0) != 0 }
        }
    }

    // MARK: Core Audio reads

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    static func processObjects() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        let stride = MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        return Array(objects.prefix(Int(size) / stride))
    }

    static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func bundleID(of object: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID), value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
