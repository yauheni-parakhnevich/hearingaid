# resume processing — recover recordings that were captured but never transcribed

**Date:** 2026-08-11
**Status:** Approved design, pre-implementation
**Depends on:** [2026-07-15-recorder-design.md](2026-07-15-recorder-design.md)

## Purpose

When the post-capture pipeline dies partway through — machine sleeps, daemon is
killed, whisper crashes — the raw WAV files survive on disk but no
`transcript.md` is ever produced. Today that audio is unrecoverable through the
tool: the only code path that transcribes lives inside
`RecordingSession.finish()`, reachable only from a live capture session.

Add a `process` command that runs the post-capture pipeline against recording
folders that already exist on disk.

Two such folders exist today:

| Folder | Present | Died during |
|---|---|---|
| `2026-08-06_11-03-52` | `you.raw.wav`, `others.raw.wav`, `others.16k.wav` | whisper on `others` |
| `2026-08-10_14-33-27` | `you.raw.wav`, `others.raw.wav`, `you.16k.wav` | whisper on `you` |

## Goals

- Recover a transcript from any recording folder that still has usable audio.
- Be idempotent and resumable from *any* crash point in the pipeline, not just
  the two states observed above.
- Reuse expensive intermediate work (the 16 kHz downsample) when it is provably
  complete, regenerate it when it is not.
- Never interfere with a recording that is currently in flight.

## Non-goals (YAGNI)

- No partial-transcript recovery from a half-written whisper `.json`. A stale
  `.json` is deleted and whisper is re-run — a truncated JSON would silently
  yield a truncated transcript, which is worse than spending the CPU.
- No progress bar or ETA. Per-stage log lines only.
- No parallelism across folders or across tracks. Whisper already saturates the
  machine.
- No new config keys.

## Architecture

### 1. `PostProcessor` — extract the pipeline from `RecordingSession`

New unit `Sources/HearingAidCore/PostProcessor.swift`. Owns everything
`RecordingSession.finish()` does *after* capture stops, with no knowledge of
capture at all.

```swift
public struct PostProcessor {
    public init(config: Config, log: @escaping (String) -> Void = { _ in })
    public func process(folder: URL, startedAt: Date) async throws
}
```

Steps:

1. For each tag in `["you", "others"]`, transcribe the track (below).
2. Merge segments → `transcript.md` (header from `startedAt`).
3. Write `meta.json`.
4. Archive each raw WAV → `<tag>.m4a`, then delete the raw WAV. Skipped for a
   track whose source *was* already the m4a.

Per-track transcription:

1. **Resolve source** — `<tag>.raw.wav` if present, else `<tag>.m4a`, else
   throw `noAudio(tag)`.
2. **Resolve the 16 kHz input** — if `<tag>.16k.wav` exists *and* its duration
   matches the source duration within 1 s, reuse it. Otherwise regenerate via
   `AudioProcessing.downsampleToWhisperWav`. The duration check is an
   `AVAudioFile.length / sampleRate` read of both headers — no sample data is
   loaded, so it is effectively free, and it is what makes reuse safe against a
   16k file truncated by a mid-downsample crash.
3. Delete any stale `<tag>.json`, run whisper, parse segments.
4. Delete `<tag>.16k.wav` and `<tag>.json`.

`RecordingSession.finish()` becomes: stop both captures, call
`PostProcessor.process`, return the folder. The transcription, merge, meta, and
archive logic is deleted from `RecordingSession` — it has one copy, in
`PostProcessor`.

Rationale for reuse-with-verification over unconditional regeneration: the
`others` track in `2026-08-06_11-03-52` is 2.5 h, and
`downsampleToWhisperWav` reads the entire 3.4 GB source into a single
`AVAudioPCMBuffer`. Skipping that when the existing 16k file is provably
complete avoids the pipeline's single largest memory spike.

### 2. `RecordingFolder` — folder naming, both directions

New unit `Sources/HearingAidCore/RecordingFolder.swift`. Resume needs the
inverse of the name-formatting that `RecordingSession` currently owns privately.

```swift
public enum RecordingFolder {
    public static func name(_ date: Date) -> String            // 2026-08-11_14-33-27
    public static func date(fromName name: String) -> Date?    // inverse; nil if unparseable
    public static func headerStamp(_ date: Date) -> String     // 2026-08-11 14:33
    public static func startedAt(of folder: URL) -> Date       // name, else folder creation date
    public static func isIncomplete(_ folder: URL) -> Bool     // has audio, lacks transcript.md
    public static func scanIncomplete(baseDir: URL) throws -> [URL]  // sorted by name
}
```

`RecordingSession.folderName` stays as a thin delegate to
`RecordingFolder.name` so its existing public API and tests are unaffected.

"Has audio" means at least one of `you.raw.wav`, `others.raw.wav`, `you.m4a`,
`others.m4a` exists. A folder holding only stray `.16k.wav` files has nothing
recoverable and is not reported as incomplete.

### 3. CLI — `hearingaid process`

```
hearingaid process [<folder> ...] [--dry-run]
```

- No folder arguments → scan `config.expandedBaseDir` via `scanIncomplete`.
- One or more folder arguments → process exactly those, in the order given. A
  folder argument that does not exist is an error.
- `--dry-run` → list what would be processed and exit without doing work.

Runs the pipeline **in the CLI process**, in the foreground, not over the
daemon socket. Whisper on a 2.5 h track takes many minutes; the control socket
is single-threaded and serialized behind one lock, so routing this through the
daemon would hang `status` and `start` for the duration.

Output is one line per stage, e.g.:

```
2026-08-06_11-03-52
  you: downsampling 1.7 GB → 16 kHz
  you: transcribing (2:30:12)
  others: reusing others.16k.wav
  others: transcribing (2:30:20)
  wrote transcript.md (1043 segments)
  archiving you.m4a
  archiving others.m4a
done: /Users/…/Recordings/2026-08-06_11-03-52
```

Error handling: a folder that fails prints its error and processing continues
with the next folder. The command exits non-zero if any folder failed.

### 4. Active-recording guard

A folder being recorded into right now looks exactly like an incomplete one —
raw WAVs present, no transcript — so an unguarded scan would run whisper over a
half-written file while the daemon still holds it open.

`Reply` gains `public var folder: String?`, defaulting to `nil` in its
initializer so existing call sites and the wire format are unaffected (an
absent key decodes to `nil`). The daemon sets it to the active session's folder
path on `start` and on `status` while recording.

`process` sends `.status` before doing any work:

- reply is `state: "recording"` with a `folder` → that folder is excluded from
  scan results; naming it explicitly is a hard error.
- daemon unreachable, or `state: "idle"` → nothing is active, proceed.

`RecordingSession` exposes `public let folder: URL` (it is currently private)
so the daemon can report it.

## Testing

Tests run through the dependency-free runner: `swift run HearingAidTests`
(Command Line Tools only — no XCTest, no `swift test`). Two new suites,
`RecordingFolderTests.swift` and `PostProcessorTests.swift`, each registered in
`main.swift`.

Unit-testable without whisper or audio hardware:

- `RecordingFolder.date(fromName:)` round-trips `name(_:)`; returns `nil` for
  garbage, for an empty string, and for a plausible-but-wrong shape.
- `RecordingFolder.startedAt(of:)` falls back to folder creation date when the
  name is unparseable.
- `isIncomplete` over temp-dir fixtures: raw WAVs and no transcript → true;
  transcript present → false; only `.16k.wav` files → false; m4a and no
  transcript → true.
- `scanIncomplete` returns only incomplete folders, sorted, ignoring loose
  files and non-recording directories in `baseDir`.
- Source resolution is extracted as a pure function
  `PostProcessor.resolveSource(folder:tag:) -> Source?` (`.raw(URL)` /
  `.m4a(URL)` / `nil`) and tested over temp-dir fixtures covering both broken
  folder layouts, m4a-only, and empty.
- `Reply` with and without `folder` round-trips through `Wire`, and a payload
  with the key absent decodes to `nil` (added to `ControlProtocolTests`).

Not unit-tested: whisper invocation and the AVFoundation downsample/encode
calls, which need real binaries and multi-GB files. Verified manually by
running `process` against `2026-08-06_11-03-52` and confirming a
`transcript.md` with plausible content and both `.m4a` archives.

## Risks

- **Memory.** Regenerating a 16k file from a 3.4 GB source loads the whole
  thing into one `AVAudioPCMBuffer`. This is pre-existing behavior, unchanged
  here, and it has succeeded on exactly this file before (`others.16k.wav`
  exists and is complete). The reuse path avoids it entirely for
  `2026-08-06_11-03-52`. Streaming the downsample is out of scope.
- **Long foreground run.** `process` on a 2.5 h recording occupies the terminal
  for minutes with no way to resume mid-track if interrupted. Interrupting is
  safe — rerunning re-does at most one track's whisper pass.
