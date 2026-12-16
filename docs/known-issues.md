# Known issues and deferred work

- Audio-level fallback is heuristic. Quiet microphones, noise and notification sounds can make speech detection unreliable. Silence auto-stop still uses a fixed −50 dBFS threshold and may not trigger on some microphones.
- In recordings started by hand, system-audio capture is not automatically re-established after some output-device changes or sleep interruptions. A warning is written; a new session may be needed. Automatic meetings reconnect, with a note and up to a few seconds of silence in the system-audio track. If reconnecting takes more than four minutes while something is playing, later system-audio lines are timestamped early.
- Teams calls are recognised from Teams' use of the microphone, speaker and power assertions, not from Teams itself. Anything else that makes Teams use the microphone is recorded as a call after five seconds if Teams also keeps the Mac awake, and after a minute if it does not. Waiting on the screen before joining for more than a minute is therefore recorded. Calls that never hold a power assertion lose their first minute. If Teams keeps the speaker or a power assertion after a call, the recording runs on for up to an hour.
- The first five seconds or so of a call are not recorded. The recorded end is some seconds late, because Teams keeps the speaker for a while after leaving. Two calls less than about 20 seconds apart count as one, so a stop by hand in the first also holds for the second.
- A Mac that sleeps for more than 20 seconds during a call ends that session; if the call is still on after waking, a new one starts, unless that call was declined or stopped by hand. The microphone is not checked after a shorter sleep.
- macOS can hide the start notification during a Focus or while the screen is shared. The app cannot detect this; the menu bar icon is the reliable sign.
- A pinned microphone that fails during a device restart can emit more than one diagnostic note.
- Optional gap recovery needs a separately installed local executable and model. Its process timeout is ten minutes per invocation plus a one-second termination grace period; a stop can therefore take substantially longer than live transcription finalization.
- Timestamp parsing accepts some noncanonical forms. Session recovery and session creation do not apply identical URL normalization.
- The platform audio writer has no direct unit coverage. Core logic tests do not establish actual capture quality or correct menu placement on every display arrangement.
- Source builds use a local signing identity and are not notarized releases. There is no automatic updater.
- There is no retention cleanup beyond meeting audio, application-level encryption, in-app transcript editor or verified speaker diarization.
