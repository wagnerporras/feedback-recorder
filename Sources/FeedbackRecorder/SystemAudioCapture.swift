import Foundation
import CoreAudio
import AVFAudio
import FeedbackCore

enum SystemAudioError: LocalizedError {
    case coreAudio(String, OSStatus)
    var errorDescription: String? {
        if case .coreAudio(let what, let status) = self { return "\(what) failed (\(status))" }
        return nil
    }
}

/// Core Audio process tap, mono mixdown, via a private aggregate device.
///
/// Records every process except this one, or only the meeting app when given a `meeting` rule. A
/// tap of everything also records whatever plays the microphone back, such as an audio mixer.
///
/// The aggregate device is tied to the output that was the default when it was built. For a
/// meeting, a once-a-second check rebuilds it when the output or the app's processes change, the
/// Mac wakes or audio stops arriving, and every gap is filled with silence.
final class SystemAudioCapture: AudioSource, @unchecked Sendable {
    private let channel: Channel
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    private let queue = DispatchQueue(label: "feedback-recorder.system-audio")
    private let meeting: MeetingRule?
    private let onNote: @Sendable (String) -> Void
    /// Owns building and tearing down; the audio callbacks arrive on `queue`.
    private let control = DispatchQueue(label: "feedback-recorder.system-audio-control")
    private var policy = SystemAudioReconnect()
    private var monitor: DispatchSourceTimer?
    private var disconnected = false
    /// Host time at which the audio received so far ends. Used only on `queue`, except that
    /// `control` reads it through `queue.sync`.
    private var receivedUntil: UInt64?
    private var tapFormat: AVAudioFormat?
    private var stallNoted = false

    init(channel: Channel = .them, meeting: MeetingRule? = nil, onNote: @escaping @Sendable (String) -> Void = { _ in }) {
        self.channel = channel; self.meeting = meeting; self.onNote = onNote
    }

    /// Creates and destroys a tap so the system-audio permission prompt appears at launch, not mid-call.
    static func probePermission() throws {
        let description = try makeDescription()
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create tap")
        AudioHardwareDestroyProcessTap(tap)
    }

    func start() async throws -> AsyncStream<AudioChunk> {
        let (stream, cont) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(256))
        try control.sync {
            continuation = cont
            let output = currentOutput()
            try build(tapping: output?.tapped ?? [])
            guard meeting != nil else { return }
            if let output { policy.built(output) }
            queue.sync { receivedUntil = mach_absolute_time() }
            let timer = DispatchSource.makeTimerSource(queue: control)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.reconnectIfNeeded() }
            monitor = timer
            timer.resume()
        }
        return stream
    }

    private func reconnectIfNeeded() {
        // With none of the app's processes left there is nothing to record.
        let output = currentOutput().flatMap { $0.tapped.isEmpty ? nil : $0 }
        let last = queue.sync { receivedUntil } ?? 0
        let now = mach_absolute_time()
        let sinceBuffer = now > last ? Double(now - last) * ChannelClock.machSecondsPerTick() : 0
        let playing = output?.tapped.contains { MeetingWatcher.number($0, kAudioProcessPropertyIsRunningOutput) == 1 } ?? false
        guard let reason = policy.check(output: output, secondsSinceBuffer: sinceBuffer,
                                        uptime: TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9,
                                        continuous: MeetingWatcher.now(), playing: playing), let output else {
            if sinceBuffer < 1 { stallNoted = false }
            if !playing, sinceBuffer > 1 { fillQuiet() }
            return
        }
        teardown()
        do {
            try build(tapping: output.tapped)
            policy.built(output)
            disconnected = false
            switch reason {
            case .outputChanged: onNote("system audio reconnected after the output changed")
            case .processesChanged: break
            case .woke: onNote("system audio reconnected after the Mac woke")
            case .stalled:
                if !stallNoted { onNote("system audio stopped arriving and was reconnected") }
                stallNoted = true
            }
        } catch {
            policy.failed()
            if !disconnected { onNote("system audio was lost and could not be reconnected yet: \(error.localizedDescription)") }
            disconnected = true
        }
    }

    /// Nothing is playing, so the tap delivers nothing. Fills in up to half a second ago, which
    /// leaves room for playback that is just beginning.
    private func fillQuiet() {
        queue.sync {
            guard let tapFormat, let from = receivedUntil else { return }
            let until = mach_absolute_time() - UInt64(0.5 / ChannelClock.machSecondsPerTick())
            let silence = SilencePadding.chunks(channel: channel, format: tapFormat, from: from, to: until)
            guard !silence.isEmpty else { return }
            silence.forEach { continuation?.yield($0) }
            receivedUntil = until
        }
    }

    /// Runs on `queue` for every buffer of a meeting.
    private func fillGap(before chunk: AudioChunk) {
        if let receivedUntil {
            for silence in SilencePadding.chunks(channel: channel, format: chunk.buffer.format, from: receivedUntil, to: chunk.hostTime) {
                continuation?.yield(silence)
            }
        }
        let seconds = Double(chunk.buffer.frameLength) / chunk.buffer.format.sampleRate
        receivedUntil = chunk.hostTime + UInt64(seconds / ChannelClock.machSecondsPerTick())
    }

    private func build(tapping processes: [AudioObjectID]) throws {
        let description = try meeting == nil ? Self.makeDescription() : Self.makeDescription(tapping: processes)
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID), "create tap")
        do {
            let outputUID = try Self.defaultOutputUID()
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "FeedbackRecorder System Audio",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
            ]
            try Self.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "create aggregate device")

            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var asbd = AudioStreamBasicDescription(); var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd), "read tap format")
            guard let format = AVAudioFormat(streamDescription: &asbd) else { throw SystemAudioError.coreAudio("tap format", -1) }

            queue.sync { tapFormat = format }
            let channel = self.channel
            try Self.check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, inInputData, inInputTime, _, _ in
                guard let self,
                      let raw = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inInputData, deallocator: nil),
                      let copy = raw.deepCopy() else { return }
                // The tap does not promise a host time on every callback. An unset one reads as 0,
                // which `ChannelClock` would take for "this channel started before the session" and
                // then place every Them line at [00:00]. Fall back to the current host time, which
                // is within one buffer of the truth.
                let ts = inInputTime.pointee
                let host = (ts.mFlags.contains(.hostTimeValid) && ts.mHostTime != 0) ? ts.mHostTime : mach_absolute_time()
                let chunk = AudioChunk(channel: channel, buffer: copy, hostTime: host)
                if self.meeting != nil { self.fillGap(before: chunk) }
                self.continuation?.yield(chunk)
            }, "create io proc")
            try Self.check(AudioDeviceStart(aggregateID, procID), "start aggregate device")
        } catch {
            teardown()
            throw error
        }
    }

    func stop() async {
        control.sync {
            monitor?.cancel(); monitor = nil
            teardown()
            continuation?.finish(); continuation = nil
        }
    }

    /// Stops and destroys whatever Core Audio objects currently exist, in reverse creation order.
    /// Safe to call regardless of how far `build()` got — each step is independently guarded.
    private func teardown() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }

    // MARK: helpers

    private static func makeDescription() throws -> CATapDescription {
        let own = try processObjectID(pid: getpid())
        return configured(CATapDescription(stereoGlobalTapButExcludeProcesses: [own]))
    }

    private static func makeDescription(tapping processes: [AudioObjectID]) -> CATapDescription {
        configured(CATapDescription(stereoMixdownOfProcesses: processes))
    }

    private static func configured(_ description: CATapDescription) -> CATapDescription {
        description.isMono = true
        description.isPrivate = true
        description.muteBehavior = .unmuted
        return description
    }

    private static func processObjectID(pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var pidValue = pid; var object = AudioObjectID(kAudioObjectUnknown); var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pidValue, &size, &object), "translate pid")
        return object
    }

    /// What a meeting's tap should be built against now; nil for any other capture.
    private func currentOutput() -> OutputConfiguration? {
        guard let meeting, let output = Self.defaultOutput() else { return nil }
        let processes = (MeetingWatcher.processObjects() ?? []).map { (bundleID: MeetingWatcher.bundleID(of: $0), object: $0) }
        return OutputConfiguration(deviceUID: output.deviceUID, sampleRate: output.sampleRate, tapped: meeting.processesToTap(processes).sorted())
    }

    private static func defaultOutput() -> OutputConfiguration? {
        guard let device = try? defaultOutputDevice(), device != kAudioObjectUnknown, let uid = try? uid(of: device) else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0); var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr else { return nil }
        return OutputConfiguration(deviceUID: uid, sampleRate: rate)
    }

    private static func defaultOutputUID() throws -> String { try uid(of: defaultOutputDevice()) }

    private static func defaultOutputDevice() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device), "default output device")
        return device
    }

    private static func uid(of device: AudioDeviceID) throws -> String {
        var uidAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>? = nil; var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try check(AudioObjectGetPropertyData(device, &uidAddress, 0, nil, &uidSize, &uid), "output device uid")
        guard let uid else { throw SystemAudioError.coreAudio("output device uid", -1) }
        return uid.takeRetainedValue() as String
    }

    private static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw SystemAudioError.coreAudio(what, status) }
    }
}
