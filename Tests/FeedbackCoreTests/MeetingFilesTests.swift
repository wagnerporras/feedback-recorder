import Foundation
import Testing
@testable import FeedbackCore

private let utc = TimeZone(identifier: "UTC")!
private let start = Date(timeIntervalSince1970: 1_756_830_612)   // 2025-09-02 16:30:12 UTC
private let day: TimeInterval = 86_400

/// A disposable recordings folder and transcripts folder.
private struct Fixture {
    let base: URL
    var root: URL { base.appendingPathComponent("sessions") }
    var transcripts: URL { base.appendingPathComponent("transcripts") }
    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("fr-meeting-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func session(source: SessionSource? = .teams, at date: Date = start, stop: StopReason? = .callEnded,
                 lines: [String]? = ["[00:03] Me: Example sentence.", "[00:09] Them: Example answer."]) throws -> SessionFolder {
        let folder = try SessionFolder.create(root: root, startedAt: date, timeZone: utc)
        var state = SessionState(startedAt: date, mode: .call, input: InputDevice(name: "Synthetic microphone", uid: "fixture"),
                                 systemAudio: true, engine: EngineInfo(name: "fixture", module: "fixture", locale: "en-US"),
                                 appVersion: "test", source: source)
        if let stop { state.stop(reason: stop, at: date.addingTimeInterval(3 * 60 + 5)) }
        try SessionState.encoder.encode(state).write(to: folder.stateURL)
        if let lines {
            try Data((["# Meeting", "", "- Mode: call", ""] + lines).joined(separator: "\n").utf8).write(to: folder.transcriptURL)
        }
        for name in ["me.m4a", "them.m4a"] { try Data("audio".utf8).write(to: folder.audioURL.appendingPathComponent(name)) }
        return folder
    }
    func audio(_ folder: SessionFolder) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.audioURL.path)) ?? []).sorted()
    }
    func copies() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: transcripts.path)) ?? []).sorted() }
    func clean() { try? FileManager.default.removeItem(at: base) }
}

// MARK: session metadata

@Test func onlyAutomaticSessionsCarryASource() throws {
    let f = try Fixture(); defer { f.clean() }
    let meeting = try String(contentsOf: f.session().stateURL, encoding: .utf8)
    let feedback = try String(contentsOf: f.session(source: nil).stateURL, encoding: .utf8)
    #expect(meeting.contains("\"source\" : \"teams\""))
    #expect(!feedback.contains("source"))
    #expect(try SessionState.decoder.decode(SessionState.self, from: Data(feedback.utf8)).source == nil)
}

@Test func automaticSessionsAreTitledMeeting() throws {
    let f = try Fixture(); defer { f.clean() }
    #expect(SessionHeader.make(startedAt: start, mode: .call, inputName: "x", source: .teams, timeZone: utc).title == "Meeting 2025-09-02 16:30")
    #expect(SessionHeader.make(startedAt: start, mode: .call, inputName: "x", timeZone: utc).title == "Feedback session 2025-09-02 16:30")
    _ = try f.session()
    let saved = try #require(SessionLibrary.load(roots: [f.root]).sessions.first)
    #expect(saved.name == "Meeting 2025-09-02_1630")
    #expect(saved.matches("meeting"))
}

// MARK: transcript copies

@Test func aCopyHoldsTheMeetingsFactsAndItsWords() throws {
    let f = try Fixture(); defer { f.clean() }
    let folder = try f.session(lines: ["[00:03] Me: Example sentence.", "[00:05] ![shot 001](shots/001.png)", "[00:09] Them: Example answer."])
    let copy = try MeetingTranscript.copy(folder, to: f.transcripts, timeZone: utc)
    #expect(copy.lastPathComponent == "2025-09-02_1630 Meeting.md")
    #expect(try String(contentsOf: copy, encoding: .utf8) == """
    # Meeting 2025-09-02 16:30

    - Start: 2025-09-02 16:30:12
    - End: 2025-09-02 16:33:17
    - Duration: 03:05
    - Me = microphone, Them = everyone else
    - Session folder: \(folder.url.path)

    [00:03] Me: Example sentence.
    [00:09] Them: Example answer.

    """)
    #expect(f.copies() == ["2025-09-02_1630 Meeting.md"])   // no temporary file left behind
}

@Test func aCopyNeverReplacesAnExistingFile() throws {
    let f = try Fixture(); defer { f.clean() }
    try FileManager.default.createDirectory(at: f.transcripts, withIntermediateDirectories: true)
    let mine = f.transcripts.appendingPathComponent("2025-09-02_1630 Meeting.md")
    try Data("mine".utf8).write(to: mine)
    let second = try MeetingTranscript.copy(f.session(), to: f.transcripts, timeZone: utc)
    let third = try MeetingTranscript.copy(f.session(), to: f.transcripts, timeZone: utc)
    #expect(second.lastPathComponent == "2025-09-02_1630 Meeting 2.md")
    #expect(third.lastPathComponent == "2025-09-02_1630 Meeting 3.md")
    #expect(try String(contentsOf: mine, encoding: .utf8) == "mine")
}

@Test func aCopySaysWhenTheRecordingIsIncompleteOrEmpty() throws {
    let f = try Fixture(); defer { f.clean() }
    let failed = try String(contentsOf: MeetingTranscript.copy(f.session(stop: .error), to: f.transcripts, timeZone: utc), encoding: .utf8)
    #expect(failed.contains("- The recording stopped after an error; the transcript may be incomplete"))
    let empty = try String(contentsOf: MeetingTranscript.copy(f.session(lines: []), to: f.transcripts, timeZone: utc), encoding: .utf8)
    #expect(empty.contains("(No speech was transcribed.)"))
}

@Test func aCopyExplainsTheRoomLabelWhenTheMicrophoneCarriedTheCall() throws {
    let f = try Fixture(); defer { f.clean() }
    let folder = try f.session(lines: ["[00:03] Room: Example sentence."])
    let text = try String(contentsOf: MeetingTranscript.copy(folder, to: f.transcripts, timeZone: utc), encoding: .utf8)
    #expect(text.contains("- Room = microphone carrying every voice"))
}

@Test func onlyFinishedAutomaticSessionsAreCopied() throws {
    let f = try Fixture(); defer { f.clean() }
    for folder in [try f.session(source: nil), try f.session(stop: nil)] {
        #expect(throws: (any Error).self) { try MeetingTranscript.copy(folder, to: f.transcripts, timeZone: utc) }
    }
    #expect(f.copies().isEmpty)
}

@Test func aFailedCopyLeavesTheSessionIntact() throws {
    let f = try Fixture(); defer { f.clean() }
    let folder = try f.session()
    let transcript = try Data(contentsOf: folder.transcriptURL)
    try Data("a file, not a folder".utf8).write(to: f.transcripts)
    #expect(throws: (any Error).self) { try MeetingTranscript.copy(folder, to: f.transcripts, timeZone: utc) }
    #expect(try Data(contentsOf: folder.transcriptURL) == transcript)
    #expect(f.audio(folder) == ["me.m4a", "them.m4a"])
}

// MARK: "Don't record this one"

@Test func discardingDeletesTheSessionAndOnlyItsOwnCopy() throws {
    let f = try Fixture(); defer { f.clean() }
    let folder = try f.session(), other = try f.session()
    _ = try MeetingTranscript.copy(folder, to: f.transcripts, timeZone: utc)
    _ = try MeetingTranscript.copy(other, to: f.transcripts, timeZone: utc)
    try MeetingDisposal.discard(folder, roots: [f.root], transcripts: f.transcripts)
    #expect(!FileManager.default.fileExists(atPath: folder.url.path))
    #expect(FileManager.default.fileExists(atPath: other.stateURL.path))
    #expect(f.copies() == ["2025-09-02_1630 Meeting 2.md"])
}

@Test func discardingRefusesAnythingButAnAutomaticSessionInsideTheRecordingsFolder() throws {
    let f = try Fixture(); defer { f.clean() }
    let feedback = try f.session(source: nil)
    let meeting = try f.session()
    let elsewhere = f.base.appendingPathComponent("elsewhere")
    let nested = meeting.url.appendingPathComponent("nested")
    let link = f.root.appendingPathComponent("link")
    try FileManager.default.copyItem(at: meeting.url, to: elsewhere)
    try FileManager.default.copyItem(at: elsewhere, to: nested)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
    let refused = [feedback.url, elsewhere, nested, link, f.root, f.root.appendingPathComponent("../elsewhere"),
                   f.root.appendingPathComponent("missing"), meeting.url.appendingPathComponent("..")]
    for url in refused {
        #expect(throws: (any Error).self) {
            try MeetingDisposal.discard(SessionFolder(url: url), roots: [f.root], transcripts: f.transcripts)
        }
    }
    for url in [feedback.stateURL, SessionFolder(url: elsewhere).stateURL, SessionFolder(url: nested).stateURL] {
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}

// MARK: retention

@Test func oldMeetingAudioIsDeletedAndEverythingElseStays() throws {
    let f = try Fixture(); defer { f.clean() }
    let old = try f.session()
    try Data("notes".utf8).write(to: old.audioURL.appendingPathComponent("unrelated.txt"))
    let result = MeetingAudioRetention.sweep(roots: [f.root], days: 30, now: start.addingTimeInterval(31 * day))
    #expect(result.cleaned == [old] && result.problems.isEmpty)
    #expect(f.audio(old) == ["unrelated.txt"])
    #expect(FileManager.default.fileExists(atPath: old.transcriptURL.path))
    #expect(FileManager.default.fileExists(atPath: old.stateURL.path))
    #expect(MeetingAudioRetention.sweep(roots: [f.root], days: 30, now: start.addingTimeInterval(31 * day)).cleaned.isEmpty)
}

@Test func retentionLeavesEverySessionItMustNotTouch() throws {
    let f = try Fixture(); defer { f.clean() }
    let now = start.addingTimeInterval(31 * day)
    let kept = [
        try f.session(source: nil),                      // a feedback session
        try f.session(stop: nil),                        // still recording
        try f.session(stop: .crash),
        try f.session(lines: nil),                       // no transcript file
        try f.session(lines: ["[00:04] (Me audio stopped delivering)"]),   // nothing was transcribed
        try f.session(at: now.addingTimeInterval(-29 * day)),
    ]
    #expect(MeetingAudioRetention.sweep(roots: [f.root], days: 30, now: now).cleaned.isEmpty)
    for folder in kept { #expect(f.audio(folder) == ["me.m4a", "them.m4a"]) }
}

@Test func retentionDoesNotFollowALinkedAudioFolder() throws {
    let f = try Fixture(); defer { f.clean() }
    let folder = try f.session()
    let outside = f.base.appendingPathComponent("outside")
    try FileManager.default.moveItem(at: folder.audioURL, to: outside)
    try FileManager.default.createSymbolicLink(at: folder.audioURL, withDestinationURL: outside)
    #expect(MeetingAudioRetention.sweep(roots: [f.root], days: 30, now: start.addingTimeInterval(31 * day)).cleaned.isEmpty)
    #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("me.m4a").path))
}

@Test func retentionIgnoresANonsensicalAge() throws {
    let f = try Fixture(); defer { f.clean() }
    let folder = try f.session()
    #expect(MeetingAudioRetention.sweep(roots: [f.root], days: 0, now: start.addingTimeInterval(31 * day)).cleaned.isEmpty)
    #expect(f.audio(folder).count == 2)
}

@Test func theNewestFeedbackSessionIsFoundBehindANewerMeeting() throws {
    let f = try Fixture(); defer { f.clean() }
    let feedback = try f.session(source: nil)
    let meeting = try f.session(at: start.addingTimeInterval(3600))
    #expect(SessionRecovery.newestSession(root: f.root) == meeting)
    #expect(SessionRecovery.newestSession(root: f.root, feedbackOnly: true) == feedback)
}
