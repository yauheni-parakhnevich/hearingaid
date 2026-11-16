# Mic-only recording — design

**Date:** 2026-11-16
**Status:** approved

## Problem

Every recording captures two tracks: the microphone (`you`) and system audio
(`others`). For an in-person meeting there is no call — system audio is empty
noise, and the system-audio TCC permission is a pointless requirement. Worse,
the microphone picks up the whole room, so labelling every line `You:` is wrong.

## Usage

```sh
hearingaid start --mic-only
hearingaid stop
```

Default `start` is unchanged: mic + system audio.

## Rule

A mic-only recording stores its single track under the tag `room`, not `you`.
The folder's files are the only record of its mode — no marker file, no daemon
state — so `process` recovers a crashed mic-only recording exactly like a
dual-track one.

| Layout | Tracks | Detected when | Transcript lines |
| --- | --- | --- | --- |
| `.dual` | `you`, `others` | no `room.*` file | `**[00:00:03] You:** text` |
| `.room` | `room` | `room.raw.wav` or `room.m4a` exists | `**[00:00:03]** text` |

Inferring mic-only from a missing `others` track was rejected: it would turn a
genuine system-capture failure into a silently one-sided transcript. A `.dual`
folder missing a track still fails with `noAudio`.

A folder holding both a `room.*` file and a `you.*` or `others.*` file is
ambiguous; processing throws `PostProcessorError.mixedLayout` rather than guess.

## Components

**`ControlProtocol`** — `Command` gains `startMicOnly`. It is a raw-value
string enum, so the wire format is unchanged otherwise. The CLI and daemon ship
in the same `.app`, so there is no cross-version concern.

**CLI (`Start`)** — `@Flag(name: .long) var micOnly = false`; sends
`.startMicOnly` when set, `.start` otherwise.

**Daemon (`DaemonState.handle`)** — `.start` and `.startMicOnly` share one
path, parameterised by `micOnly`. Mic-only skips the system-audio TCC check
entirely. The session remembers its mode; `status` appends ` (mic only)`:
`recording 143s (mic only)`.

**`RecordingSession`** — `init(config:now:micOnly:)`, `micOnly` defaulting to
`false`. Mic-only writes `room.raw.wav` and never creates a `SystemCapture`.
`finish()` stops only what was started.

**`RecordingFolder`**
- `enum Layout { case dual, room }` with `tags`: `["you", "others"]` and
  `["room"]`.
- `layout(of folder: URL) throws -> Layout` — `.room` if any `room.raw.wav` /
  `room.m4a` exists; throws `PostProcessorError.mixedLayout` if `you.*` / `others.*` also exist;
  `.dual` otherwise.
- `hasAudio` checks all three tags (`you`, `others`, `room`), so a crashed
  mic-only folder counts as incomplete and `process` picks it up.
- The static `tags` constant is replaced by `Layout.tags` at every use.

**`PostProcessor.process`**
- Resolves the layout once, up front, before repair.
- `repairUnfinalizedAudio`, the transcribe loop, and the archive loop iterate
  `layout.tags`.
- Transcript text comes from a new pure
  `static func render(layout:segments:header:) -> String`, which calls
  `TranscriptMerger.merge` for `.dual` and `TranscriptMerger.unlabeled` for
  `.room`.
- `meta.json` gains `"tracks": [...]`, the layout's tags.
- `--language` needs no change: it renames outputs and swaps the model,
  independent of layout.

**`TranscriptMerger.unlabeled(_ segments: [Segment], header: String)`** —
sorted by start; `**[hh:mm:ss]** text` per line; same header block as `merge`.

## Errors

- Mic fails to start in mic-only mode → `start failed: …`, as today.
- Mixed layout → `PostProcessorError.mixedLayout`, message names the folder's
  conflicting files.
- `.dual` missing a track → existing `noAudio`, unchanged.

## Testing

`swift run HearingAidTests`. The pipeline itself shells out to whisper and is
not unit-tested today; the new logic is kept in pure functions that are.

- `RecordingFolder.layout`: empty folder → `.dual`; `room.raw.wav` → `.room`;
  `room.m4a` → `.room`; `room.m4a` + `you.m4a` → throws `mixedLayout`.
- `RecordingFolder.hasAudio` / `isIncomplete`: true for a folder with only
  `room.raw.wav`.
- `PostProcessor.repairUnfinalizedAudio`: repairs an unfinalized
  `room.raw.wav`.
- `PostProcessor.render`: `.room` produces unlabelled lines in start order;
  `.dual` output identical to `TranscriptMerger.merge`.
- `TranscriptMerger.unlabeled`: format and ordering.
- `Wire` round-trip for `Command.startMicOnly`.

## Docs

README: `start --mic-only` under Usage; `room.m4a` in Output; mic-only needs
only the Microphone permission.

## Out of scope

- A config default for mic-only.
- Telling speakers apart within the room (diarization).
