# hearingaid

A headless macOS meeting recorder and transcriber. It captures your microphone
and the system audio output as two separate tracks, transcribes both locally
with [whisper.cpp](https://github.com/ggerganov/whisper.cpp), and merges them
into a single speaker-labelled markdown transcript.

Capture, transcription and merging run locally. The one exception is the
meeting summary: each transcript is sent to Anthropic through `claude -p` to
write `summary.md`. Set `"summarize": false` to keep everything on the machine.

## How it works

A launchd agent runs a daemon that listens on a Unix socket in
`~/Library/Application Support/hearingaid/`. The CLI (`start`, `stop`,
`status`) is a thin client that talks to it.

On `start` the daemon opens two captures into a timestamped folder:

| Track | Source | Capture path |
| --- | --- | --- |
| `you` | Microphone | `AVAudioEngine` input tap |
| `others` | System audio output | Core Audio process tap in a private aggregate device |

On `stop` the post-processing pipeline runs: each track is downsampled to
16 kHz, transcribed with `whisper-cli`, and the two segment lists are merged by
timestamp into `transcript.md`. The raw wavs are then archived to m4a and
deleted.

## Requirements

- macOS 14.4 or later (the Core Audio process tap API)
- Swift 6.0 toolchain — Command Line Tools is enough, Xcode is not required
- whisper.cpp, built, plus at least one model

The default config uses `ggml-large-v3-turbo.bin` for everything: English
(`whisperModel`), and language detection, other languages and the `--language`
flag (`multilingualModel`). For faster, rougher English, point `whisperModel`
at an English-only model such as `ggml-base.en.bin`.

It also expects whisper.cpp's Silero VAD model (`ggml-silero-v6.2.0.bin`,
`vadModel`), which skips silence. Without that file transcription still runs,
but whisper tends to invent repeated sentences wherever a track is silent. Set
`vadModel` to `""` to turn it off.

## Build and install

```sh
scripts/make-app.sh                              # builds and signs dist/hearingaid.app
dist/hearingaid.app/Contents/MacOS/hearingaid install
```

**The `.app` bundle is required.** A bare CLI binary has no responsible code
identity, so macOS never fires the system-audio TCC prompt — and an
unauthorized process tap does not error, it just returns all-zero buffers. The
result is a recording where the `others` track is silent. `make-app.sh` always
rebuilds before assembling the bundle, so the shipped binary can't drift from
the source.

`install` writes `~/Library/LaunchAgents/com.hearingaid.daemon.plist` and
bootstraps it. Daemon stdout and stderr go to `~/Library/Logs/hearingaid.log`
— capture warnings about sample-rate mismatches and header patches only exist
there.

### Permissions

Two prompts, both on first `start`:

- **Microphone** — the ordinary TCC path, prompts normally.
- **System audio** — System Settings → Privacy & Security → Screen & System
  Audio Recording. Requested through the private TCC SPI, since Core Audio
  gives no error when the tap is unauthorized.

`start --mic-only` needs only the Microphone permission.

## Usage

```sh
hearingaid start                 # begin recording
hearingaid start --mic-only      # microphone only, for in-person meetings
hearingaid status                # "recording 143s" or "idle"
hearingaid stop                  # stop, transcribe, merge, archive
hearingaid summarize             # summaries for every recording that lacks one
hearingaid uninstall             # remove the launchd agent
```

`--mic-only` skips system audio. The single track is saved as `room`, not
`you` — the mic hears everyone in the room — and the transcript has no speaker
labels:

```markdown
**[00:00:03]** morning everyone
**[00:00:06]** let's start with the budget
```

`stop` blocks until the transcript is written — whisper takes minutes on a long
meeting.

### Summaries

After `stop`, the daemon starts `hearingaid summarize <folder>` in the
background and returns immediately; the summary appears a few minutes later
and its progress goes to `~/Library/Logs/hearingaid.log`. `process` summarizes
each folder it finishes (except `--language` passes).

`summary.md` is an English meeting note — executive summary, topics, decisions,
an action-item table, risks and open questions — whatever language the meeting
was in. It is written by `claude -p` with no tools, no MCP servers and none of
your own Claude Code hooks or plugins.

```sh
hearingaid summarize                         # every finished recording without a summary
hearingaid summarize --force                 # redo all of them
hearingaid summarize ~/Recordings/2026-09-04_14-04-30
```

A failed summary leaves no `summary.md`, so a later bare `summarize` retries it.

### Live audio stream

While the daemon runs it also serves `~/Library/Application Support/hearingaid/audio.sock`,
a read-only stream of the audio being recorded, for live tools such as
teleprompter. Frames are `track:UInt8 length:UInt32(BE) payload`: tracks
0/1/2 (`you`/`others`/`room`) carry PCM s16le 16 kHz mono, and track 255 carries
JSON events — `state` (sent on connect when idle; a client connecting
mid-recording gets the `started` event instead), `started` (folder, micOnly,
startedAt) and `stopped`, sent when capture ends, before transcription. A slow
subscriber loses its oldest audio rather than slowing capture. Nothing is
converted while no one is subscribed. `scripts/live-probe.py` prints what is
arriving.

### Recovering unfinished recordings

If the daemon is killed mid-recording (crash, logout, reboot) or dies during
transcription, the folder is left with audio and no transcript. `process`
picks those up:

```sh
hearingaid process                       # every unfinished recording under baseDir
hearingaid process --dry-run             # list what would be processed
hearingaid process ~/Recordings/2026-09-04_14-04-30
```

It repairs wav headers that were never finalized, reuses intermediate files
only when they provably cover the whole source, and skips the folder that is
being recorded into right now.

### Language detection

With `"language": "auto"` (the default), each recording's language is detected
before transcription. Up to five 30-second windows are sampled from each track
and checked with the multilingual model; answers below 50% confidence (silence
lands around 35%) are ignored, and the language with the most confidence
overall wins. English stays on the fast `.en` model; anything else is
transcribed with the multilingual model in that language. If nothing is
confident, or the multilingual model is missing, it falls back to English.

Detection adds roughly 15–20 seconds. `meta.json` records the result under
`detectedLanguage`. Set `language` to a code such as `"en"` to skip it.

### Transcribing in another language

```sh
hearingaid process ~/Recordings/2026-09-04_14-04-30 --language ru
```

Additive: it switches to the multilingual model and writes
`transcript_RU.md` and `meta_RU.json` alongside the existing transcript rather
than replacing it. Needs explicit folders.

## Output

```
~/Recordings/2026-09-04_14-04-30/
├── you.m4a           # microphone, archived
├── others.m4a        # system audio, archived
├── transcript.md
├── summary.md        # English meeting note, written by claude -p
└── meta.json         # start time, model and language actually used
```

A mic-only recording holds `room.m4a` instead of `you.m4a` + `others.m4a`;
`meta.json` lists the tracks under `"tracks"`.

`transcript.md` interleaves both tracks in timestamp order:

```markdown
# Recording — 2026-09-04 14:04

**[00:00:03] You:** morning, can you hear me
**[00:00:06] Others:** yep, coming through fine
```

## Configuration

`~/Library/Application Support/hearingaid/config.json`. Any missing key falls
back to its default, so adding a field never resets the others.

```json
{
  "baseDir": "~/Recordings",
  "whisperBinary": "/path/to/whisper.cpp/build/bin/whisper-cli",
  "whisperModel": "/path/to/whisper.cpp/models/ggml-large-v3-turbo.bin",
  "multilingualModel": "/path/to/whisper.cpp/models/ggml-large-v3-turbo.bin",
  "vadModel": "/path/to/whisper.cpp/models/ggml-silero-v6.2.0.bin",
  "language": "auto",
  "audioFormat": "m4a",
  "summarize": true,
  "claudeBinary": "~/.local/bin/claude",
  "summaryModel": "opus"
}
```

## Tests

```sh
swift run HearingAidTests
```

Not `swift test` — Command Line Tools ships neither XCTest nor swift-testing,
so `HearingAidTests` is a dependency-free runner built as an ordinary
executable target.

## Layout

```
Sources/HearingAidCore/     capture, transcription, post-processing
Sources/hearingaid/         CLI and daemon
Sources/HearingAidTests/    test runner and tests
scripts/make-app.sh         bundle assembly and signing
docs/superpowers/           design specs and implementation plans
```

Notable pieces in `HearingAidCore`:

- `SystemCapture` / `MicCapture` — the two capture paths
- `RateAdaptingWriter` — converts incoming buffers onto the file's format when
  the hardware rate changes mid-recording
- `SampleRateFix` — a Bluetooth headset dropping to HFP reports a rate that
  isn't the rate it delivers, leaving a track that plays 2–3× fast; frames over
  wall-clock time is the ground truth used to patch the header
- `WavRepair` — restores the size fields of a wav whose writer was never closed
- `PostProcessor` — the whole post-capture pipeline, re-runnable end to end
- `AudioBroadcaster` / `LiveTap` — the live stream on `audio.sock`

## Known limitations

- An audio route change during recording restarts the mic engine, and
  `AVAudioEngine.installTap` can raise an Objective-C exception that Swift's
  `try?` cannot catch — which aborts the daemon. The retry path guards against
  the common transient-format case, but not all of them.
- One recording at a time. `start` while recording is rejected.
- Speaker labels are per-track, not per-person: everyone on the far end of the
  call is `Others`. A mic-only recording has no labels at all.

## License

Copyright 2026 Yauheni Parakhnevich

Licensed under the [Apache License, Version 2.0](LICENSE). Provided "AS IS",
without warranties or conditions of any kind.

This tool records audio. You are responsible for complying with the recording
and consent laws that apply where you use it.
