import AVFAudio
import Foundation

/// What a system-audio tap was built against.
public struct OutputConfiguration: Sendable, Equatable {
    public var deviceUID: String
    public var sampleRate: Double
    /// The processes being recorded, for a tap that does not record all of them.
    public var tapped: [UInt32]
    public init(deviceUID: String, sampleRate: Double, tapped: [UInt32] = []) {
        self.deviceUID = deviceUID; self.sampleRate = sampleRate; self.tapped = tapped
    }
}

/// Decides when a running system-audio tap has to be rebuilt.
public struct SystemAudioReconnect: Sendable {
    public enum Reason: Sendable, Equatable { case outputChanged, processesChanged, woke, stalled }

    static let stallAfter: TimeInterval = 5
    static let firstDelay: TimeInterval = 2
    static let longestDelay: TimeInterval = 30

    private var running: OutputConfiguration?
    private var connected = false
    private var woke = false
    private var playingSince: TimeInterval?
    private var lastCheck: (uptime: TimeInterval, continuous: TimeInterval)?
    private var delay = Self.firstDelay
    private var notBefore: TimeInterval = 0

    public init() {}

    public mutating func built(_ output: OutputConfiguration) {
        running = output; connected = true; woke = false
    }

    public mutating func failed() { connected = false }

    /// `uptime` stops while the Mac sleeps and `continuous` does not, so the two drifting apart
    /// is how a sleep shows. `playing` says whether anything being recorded is using the speaker: a tap
    /// delivers nothing while nothing plays, so only then is missing audio a stall.
    public mutating func check(output: OutputConfiguration?, secondsSinceBuffer: TimeInterval,
                               uptime: TimeInterval, continuous: TimeInterval, playing: Bool = false) -> Reason? {
        if let last = lastCheck, (continuous - last.continuous) - (uptime - last.uptime) > 1 { woke = true }
        lastCheck = (uptime, continuous)
        playingSince = playing ? playingSince ?? uptime : nil
        guard let output else { return nil }

        let reason: Reason
        if woke { reason = .woke }
        else if let running, connected, output.deviceUID == running.deviceUID, output.sampleRate == running.sampleRate,
                output.tapped != running.tapped { reason = .processesChanged }
        else if output != running || !connected { reason = .outputChanged }
        else if secondsSinceBuffer >= Self.stallAfter, let playingSince, uptime - playingSince >= Self.stallAfter { reason = .stalled }
        else {
            if secondsSinceBuffer < 1 { delay = Self.firstDelay; notBefore = 0 }
            return nil
        }
        guard uptime >= notBefore else { return nil }
        notBefore = uptime + delay
        delay = min(delay * 2, Self.longestDelay)
        return reason
    }
}

/// Silence standing in for time in which a tap delivered nothing. Transcript times follow the amount of audio
/// received, so an unfilled gap would shift every later line.
public enum SilencePadding {
    static let maximumSeconds = 240
    /// Shorter differences are jitter between buffers.
    static let minimumSeconds = 0.25

    public static func chunks(channel: Channel, format: AVAudioFormat, from start: UInt64, to end: UInt64,
                              secondsPerHostTick: Double = ChannelClock.machSecondsPerTick()) -> [AudioChunk] {
        guard end > start, Double(end - start) * secondsPerHostTick >= minimumSeconds else { return [] }
        var remaining = min(Double(end - start) * secondsPerHostTick, Double(maximumSeconds))
        var chunks: [AudioChunk] = []
        while remaining > 0 {
            let seconds = min(1, remaining)
            let frames = AVAudioFrameCount((seconds * format.sampleRate).rounded())
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { break }
            buffer.frameLength = frames
            for part in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                if let data = part.mData { memset(data, 0, Int(part.mDataByteSize)) }
            }
            chunks.append(AudioChunk(channel: channel, buffer: buffer,
                                     hostTime: start + UInt64(Double(chunks.count) / secondsPerHostTick)))
            remaining -= seconds
        }
        return chunks
    }
}
