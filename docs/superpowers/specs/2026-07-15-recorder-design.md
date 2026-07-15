# recorder — headless meeting recorder + transcriber

**Date:** 2026-07-15
**Status:** Approved design, pre-implementation
**Platform:** macOS 26.5 (Tahoe), Apple Silicon

## Purpose

Record everything the user hears (system audio output) and says (microphone)
during meetings, then produce a speaker-labeled markdown transcript. Fully
local, fully headless — no GUI, no menu bar, no dock icon. Controlled from a
CLI. Recordings land in a folder.

## Goals

- Capture mic + all system audio as two time-aligned tracks.
- On stop, transcribe each track locally with whisper.cpp.
- Merge into one markdown transcript labeled `You:` (mic) / `Others:` (system).
- Keep compressed audio archives alongside the transcript.
- Run as an always-on background daemon; start/stop over a CLI.

## Non-goals (YAGNI)

- No live/real-time transcription (transcribe only after stop).
- No AI summaries / action items yet (transcript only).
- No per-person diarization within system audio (just You vs Others).
- No cloud anything. No GUI.

## Architecture

Single Swift binary, two roles:

- **`recorder daemon`** — resident process launched by a launchd LaunchAgent at
  login. Idle until told. Owns audio capture and the transcription pipeline.
  Listens on a Unix domain socket for commands.
- **`recorder <cmd>`** — thin CLI client. Connects to the socket, sends a
  command, prints the reply. Commands:
  - `start` — begin a recording session
  - `stop` — end session, run transcription, write outputs
  - `status` — idle / recording (+ elapsed), last output path
  - `install` / `uninstall` — write/remove the LaunchAgent plist, load/unload it

Single binary keeps one build and one code signature (matters for TCC — see
Permissions). launchd runs `recorder daemon`; the user only ever types
`recorder start` / `recorder stop`.

### Components (isolated units)

| Unit | Responsibility | Depends on |
|---|---|---|
| `CLI` | parse args, talk to socket | swift-argument-parser |
| `ControlServer` | Unix socket, command dispatch | Foundation |
| `MicCapture` | record mic → WAV | AVAudioEngine |
| `SystemCapture` | record system output → WAV | Core Audio process tap |
| `RecordingSession` | own t0, both writers, lifecycle | MicCapture, SystemCapture |
| `Transcriber` | run whisper-cli on a wav, parse JSON | whisper.cpp binary |
| `TranscriptMerger` | merge segments → markdown | — |
| `Archiver` | WAV → m4a (AAC) | AVFoundation |
| `Config` | load/save JSON config | Foundation |

Each is independently testable: `TranscriptMerger` and `Config` are pure;
`Transcriber` takes a wav path and returns segments; capture units expose
start(at: t0) / stop() and write a file.

## Audio capture

Two independent sources, both started at the same `t0` so segment timestamps
from each track are directly comparable.

| Source | API | Captures |
|---|---|---|
| You | `AVAudioEngine` input node | user microphone |
| Others | **Core Audio process tap** (`AudioHardwareCreateProcessTap` + `AudioHardwareCreateAggregateDevice`, macOS 14.4+) | mix of all system audio output |

**Why Core Audio taps, not ScreenCaptureKit:** taps are audio-only and avoid
the Screen Recording permission — the right fit for a headless audio tool.
ScreenCaptureKit is the fallback if taps prove painful.

Each source is written to a temp WAV/PCM file during the session (float PCM,
native rate — cheap, no encode load while recording).

**Edge cases:** Bluetooth headset may collapse mic + output to one low-quality
device; if the process tap can't attach (no output device), `start` fails
loudly rather than recording silence.

## Transcription pipeline (on `stop`)

1. Stop and close both WAV writers.
2. Per track: downsample to 16 kHz mono WAV (whisper input format).
3. Run `whisper-cli` per track: `-l auto -oj` (JSON with segment timestamps).
   Parse the JSON `transcription[]` (start ms, end ms, text).
4. Encode each original-rate track to **m4a/AAC** for archive; delete the
   16 kHz temp wavs.
5. Merge: tag mic segments `You`, system segments `Others`; sort all by start
   time; render markdown.

whisper.cpp integration = **shell out to `whisper-cli`** (robust, no linking).
Parse its JSON output. No library linking in v1.

## Storage layout

Base dir default `~/Recordings` (configurable). One folder per recording,
named by local start time:

```
~/Recordings/2026-07-15_14-30-02/
├── you.m4a          # mic archive
├── others.m4a       # system-audio archive
├── transcript.md    # merged, labeled, timestamped
└── meta.json        # start, end, duration, model, language
```

`transcript.md` shape:

```markdown
# Recording — 2026-07-15 14:30

**[00:00:03] You:** Hi, can you hear me?
**[00:00:05] Others:** Yes, loud and clear.
```

## Config

`~/Library/Application Support/recorder/config.json`:

```json
{
  "baseDir": "~/Recordings",
  "whisperBinary": "/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/build/bin/whisper-cli",
  "whisperModel": "/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/models/ggml-base.en.bin",
  "language": "auto",
  "audioFormat": "m4a"
}
```

Default `whisperModel` is `ggml-base.en.bin` because it is present and works out
of the box. Preferred target is `ggml-large-v3-turbo.bin` (multilingual); once
downloaded, point `whisperModel` at it and set `language` to `auto`.

Whisper is already installed on this machine:
- binary: `/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/build/bin/whisper-cli` (built, present)
- model: `ggml-large-v3-turbo.bin` not yet downloaded. `ggml-base.en.bin`
  (141 MB) is present and used as the immediate fallback default until the
  turbo model is fetched via
  `whisper.cpp/models/download-ggml-model.sh large-v3-turbo`.

## Permissions & risks (verify early)

- **Microphone (TCC):** first mic capture prompts. Needs
  `NSMicrophoneUsageDescription`. CLI/daemon must be code-signed with a stable
  identity (ad-hoc signing is fine for personal use) or TCC re-prompts / breaks.
- **System audio tap (TCC):** macOS 14.4+ process taps trigger an audio-capture
  grant. Headless launchd process + TCC prompts can be finicky; a stable signed
  identity via the LaunchAgent helps.
- **Signing:** ad-hoc sign the binary; embed an `Info.plist` with usage strings.
- **Model download:** large-v3-turbo (~1.5 GB) is a manual one-time step, not
  committed; base.en used until then.

These three (mic TCC, tap TCC, signing) are the genuine unknowns and are the
first thing to validate in implementation — a tiny spike proving both captures
write non-silent audio before building the rest.

## Tech stack

- SwiftPM package, one executable target.
- `swift-argument-parser` for the CLI.
- AVFoundation + Core Audio for capture/encode.
- launchd LaunchAgent plist written by `recorder install`
  (`~/Library/LaunchAgents/com.<user>.recorderd.plist`, RunAtLoad + KeepAlive).
- Unix domain socket under `~/Library/Application Support/recorder/`.

## Open items

- Exact TCC behavior for a signed headless daemon (validate in spike).
- Whether to also emit a mixed single-file archive (deferred; two tracks for now).
