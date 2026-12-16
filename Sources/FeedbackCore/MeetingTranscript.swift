import Foundation

/// The text-only copy of a finished automatic meeting, kept apart from the recording.
public enum MeetingTranscript {
    public enum CopyError: LocalizedError {
        case notAFinishedMeeting, noFreeName
        public var errorDescription: String? {
            switch self {
            case .notAFinishedMeeting: "This session is not a finished meeting."
            case .noFreeName: "The transcripts folder already has too many files for this minute."
            }
        }
    }

    /// Writes `<yyyy-MM-dd_HHmm> Meeting.md` into `directory`, numbering it if that name is taken.
    /// The session itself is only read.
    public static func copy(_ folder: SessionFolder, to directory: URL, timeZone: TimeZone = .current) throws -> URL {
        let state = try SessionState.decoder.decode(SessionState.self, from: Data(contentsOf: folder.stateURL))
        guard state.source != nil, state.state == .stopped, let stoppedAt = state.stoppedAt else { throw CopyError.notAFinishedMeeting }
        let transcript = try String(contentsOf: folder.transcriptURL, encoding: .utf8)
        let text = render(folder: folder, state: state, stoppedAt: stoppedAt, transcript: transcript, timeZone: timeZone)

        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".meeting-\(UUID().uuidString).tmp")
        defer { try? files.removeItem(at: temporary) }
        try Data(text.utf8).write(to: temporary, options: .withoutOverwriting)
        let stem = "\(SessionFolder.folderName(for: state.startedAt, timeZone: timeZone)) Meeting"
        for number in 1...999 {
            let destination = directory.appendingPathComponent(number == 1 ? "\(stem).md" : "\(stem) \(number).md")
            if try moveWithoutReplacing(temporary, to: destination) { return destination }
        }
        throw CopyError.noFreeName
    }

    /// Deletes the copies made of `folder`, recognised by the session path each copy states.
    static func removeCopies(of folder: SessionFolder, in directory: URL) throws {
        let line = folderLine(folder)
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.pathExtension == "md" && entry.lastPathComponent.contains(" Meeting") {
            guard let text = try? String(contentsOf: entry, encoding: .utf8) else { continue }
            let header = text.components(separatedBy: "\n").prefix { !isTimed($0) }
            if header.contains(line) { try FileManager.default.removeItem(at: entry) }
        }
    }

    /// Whether a transcript holds at least one spoken line, rather than only notes.
    static func hasSpeech(_ transcript: String) -> Bool {
        transcript.components(separatedBy: "\n").contains { line in
            Channel.allCases.contains { isTimed(line) && body(line).hasPrefix("\($0.label): ") }
        }
    }

    private static func render(folder: SessionFolder, state: SessionState, stoppedAt: Date, transcript: String, timeZone: TimeZone) -> String {
        let format = DateFormatter(); format.timeZone = timeZone; format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        let title = format.string(from: state.startedAt)
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let lines = transcript.components(separatedBy: "\n").filter { isTimed($0) && !body($0).hasPrefix("![") }
        var out = [
            "# Meeting \(title)", "",
            "- Start: \(format.string(from: state.startedAt))",
            "- End: \(format.string(from: stoppedAt))",
            "- Duration: \(Timestamp.format(stoppedAt.timeIntervalSince(state.startedAt)))",
            "- Me = microphone, Them = everyone else",
        ]
        if lines.contains(where: { body($0).hasPrefix("\(Channel.room.label): ") }) {
            out.append("- Room = microphone carrying every voice; nothing was heard from system audio")
        }
        if state.stopReason == .error {
            out.append("- The recording stopped after an error; the transcript may be incomplete")
        }
        out += [folderLine(folder), ""]
        if !hasSpeech(transcript) { out.append("(No speech was transcribed.)") }
        return (out + lines).joined(separator: "\n") + "\n"
    }

    private static func folderLine(_ folder: SessionFolder) -> String { "- Session folder: \(folder.url.path)" }

    private static func isTimed(_ line: String) -> Bool {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return false }
        return Timestamp.parse(String(line[line.index(after: line.startIndex)..<close])) != nil
    }

    private static func body(_ line: String) -> Substring {
        guard let close = line.range(of: "] ") else { return "" }
        return line[close.upperBound...]
    }

    /// Returns false when `destination` already exists.
    private static func moveWithoutReplacing(_ source: URL, to destination: URL) throws -> Bool {
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        switch errno {
        case EEXIST:
            return false
        case ENOTSUP, EINVAL:
            // The volume has no exclusive rename; `moveItem` also refuses an existing destination.
            if FileManager.default.fileExists(atPath: destination.path) { return false }
            try FileManager.default.moveItem(at: source, to: destination)
            return true
        case let code:
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
