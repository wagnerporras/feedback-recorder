# Architecture and tradeoffs

The SwiftPM package separates a testable `FeedbackCore` library from an AppKit executable with platform adapters. The Python helper and Markdown skill consume session files independently of either coding agent.

```mermaid
flowchart LR
    Mic[Microphone] --> Controller[SessionController actor]
    Tap[System-audio tap] --> Controller
    Clipboard[Copied PNG/TIFF images] --> Controller
    Controller --> Speech[Apple Speech adapter]
    Speech --> Controller
    Controller --> Writer[SessionWriter actor]
    Controller --> Audio[WAV / AAC tracks]
    Writer --> Folder[Markdown + JSON + images]
    Folder --> Skill[Portable feedback skill]
    Skill --> Codex[Codex]
    Skill --> Claude[Claude Code]
```

## Capture and timing

`AudioSource` adapters stream timestamped buffers. Per-channel clocks align them with the session timeline. Format conversion is streaming, including its tail at shutdown. Audio levels and disk writes are handled before buffers reach the transcriber, which may consume them.

Microphone and system audio remain separate capture channels. This avoids requiring live diarization, but `Me` and `Them` do not prove speaker identity: a microphone can pick up several people. Room mode and one-sided-call labeling communicate that limitation.

## State and persistence

`SessionController` owns capture state and bounded shutdown of transcription. `SessionWriter` owns transcript and metadata rewrites, with writes scheduled 500 ms after the first pending event and atomic replacement. Save failures notify the user and stop capture. WAV tracks remain available after an interruption; a clean stop converts them to AAC. Recovery marks abandoned sessions as crashed rather than claiming successful completion.

Channel health combines transcript evidence, speech-shaped audio, stream delivery and elapsed-time checks. It is heuristic: background noise, quiet microphones and unusual audio can fool it. The UI reports evidence and warnings rather than promising complete capture.

Detected transcript gaps can be reread using an optional local transcription process. Failures leave an explanatory note. Recovery is restricted to gap ranges, and recovered text is marked with its source engine.

## Automatic meetings

`MeetingWatcher` samples once a second which of three things Teams is doing: using the microphone, using the speaker, holding a power assertion. `MeetingDetector` turns samples into calls. `MeetingRule` holds every threshold. The microphone together with a power assertion begins a call; the screen before joining uses the microphone alone, which begins one only after a longer wait. The speaker never does, so ringing is not a call unless Teams also opens the microphone. Any of the three keeps a call going, so a hold does not end it. A gap in samples longer than the end delay means the Mac slept, and ends the call at the last sample.

`MeetingAutomation` compares the call with what the recorder is doing on every sample, rather than reacting once to each change. A call that ends while a session is starting, or begins while one is finalizing, is settled on a later sample. A stop by hand declines the call at the moment it is asked for, and the decline carries over a sleep or an app launch within a minute of the same call. Both are pure values driven by tests with synthetic samples and times.

`SystemAudioReconnect` decides when the system-audio tap must be rebuilt: a changed output device or rate, a change in the app's processes, a wake, or missing audio while something is playing. Gaps are filled with silence because transcript times follow the amount of audio received.

Two things would put everyone in both tracks. A tap of all processes also records an audio mixer that plays the microphone back, so a meeting's tap takes only the Teams app's processes. Loudspeakers put the other side into the microphone; `EchoGate` removes that before transcription. Speakers distort too much for the echo to be subtracted, but its level stays a steady distance below what was played, so the gate learns that distance per frequency band and opens only for sound clearly above it. It returns every sample, muted or not, because transcript times are counted in samples. The saved track is not gated.

Copying a transcript, discarding a session and deleting old audio each check `source` in `session.json` first, so none of them can act on a recording started by hand. A copy is written to a hidden file and moved into place with a rename that fails if the name is taken.

## Menu placement

A status item can appear in several displays' menu bars. Programmatically clicking its backing button can use another display's window. The menu is instead popped up at the pointer's screen coordinates with no view-relative conversion. This also covers plain clicks while recording and Control/Command-clicks.

## Agent independence

`FeedbackAgent` selects the prompt syntax. Recording produces the same files regardless of the selection. Both installers copy the same skill and helper, which read only new transcript material and keep a session-local record of items. The workflow asks which items to implement before unapproved changes are made.

## Verification boundary

Unit tests use synthetic audio and fake adapters for timing, conversion, state, health, recovery, prompt generation and persistence. Python tests check transcript filtering, image-path containment and installation for both agents. Hardware capture, system permission dialogs and actual multi-display menu placement require manual checks. CI does not grant recording permissions or simulate a real call.
