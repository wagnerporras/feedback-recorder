import Foundation

/// Deletes one automatic session that the person said not to record.
public enum MeetingDisposal {
    public enum DisposalError: LocalizedError {
        case outsideRecordings, notAutomatic
        public var errorDescription: String? {
            switch self {
            case .outsideRecordings: "The session is not inside a recordings folder."
            case .notAutomatic: "The session was not recorded automatically."
            }
        }
    }

    /// `folder` must be a real folder directly inside one of `roots`, holding an automatic session.
    public static func discard(_ folder: SessionFolder, roots: [URL], transcripts: URL) throws {
        let url = folder.url.standardizedFileURL
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true,
              roots.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == parent }) else {
            throw DisposalError.outsideRecordings
        }
        let state = try SessionState.decoder.decode(SessionState.self, from: Data(contentsOf: SessionFolder(url: url).stateURL))
        guard state.source != nil else { throw DisposalError.notAutomatic }
        try FileManager.default.removeItem(at: url)
        try MeetingTranscript.removeCopies(of: folder, in: transcripts)
    }
}

/// Deletes the audio of old automatic meetings. Nothing else in a session is touched.
public enum MeetingAudioRetention {
    public struct Result: Sendable {
        public var cleaned: [SessionFolder] = []
        public var problems: [String] = []
    }

    public static func sweep(roots: [URL], days: Int, now: Date = Date()) -> Result {
        var result = Result()
        guard days > 0 else { return result }
        let cutoff = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        for session in SessionLibrary.load(roots: roots).sessions {
            let state = session.state, folder = session.folder
            guard state.source != nil, state.state == .stopped, let reason = state.stopReason, reason != .crash,
                  let stoppedAt = state.stoppedAt, stoppedAt < cutoff,
                  let values = try? folder.audioURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let tracks = Channel.allCases.flatMap { channel in
                ["m4a", "wav"].map { folder.audioURL.appendingPathComponent("\(channel.rawValue).\($0)") }
            }.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !tracks.isEmpty, let transcript = try? String(contentsOf: folder.transcriptURL, encoding: .utf8),
                  MeetingTranscript.hasSpeech(transcript) else { continue }
            do {
                for track in tracks { try FileManager.default.removeItem(at: track) }
                result.cleaned.append(folder)
            } catch {
                result.problems.append("\(folder.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return result
    }
}
