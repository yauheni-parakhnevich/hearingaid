# Language detection — design

**Date:** 2026-11-17
**Status:** approved

## Problem

The default config transcribes with `ggml-base.en.bin` and `language: "auto"`.
An English-only model ignores `auto`, so every recording is transcribed as
English — a Russian meeting comes out as wrong English until the user notices
and re-runs `process --language ru`.

## Rule

When the configured language is `"auto"` and no `--language` override is given,
detect the recording's language before transcribing, then:

| Detected | Model | whisper `-l` |
| --- | --- | --- |
| `en` | `whisperModel` (fast `.en`) | `en` |
| any other code | `multilingualModel` | that code |
| nothing confident | `whisperModel` | `en` |

One language per recording, applied to every track. Output stays
`transcript.md` / `meta.json` — no suffix. Detection never fails a recording:
any problem falls back to the English row.

An explicit config language (anything but `"auto"`) or `process --language`
skips detection entirely; behaviour there is unchanged.

## What whisper-cli actually does

Measured on the local build with `ggml-large-v3-turbo.bin`:

- `-l auto -dl -f x.wav` prints
  `whisper_full_with_state: auto-detected language: en (p = 0.961002)` to
  stderr and exits 0. ~1.7 s per call including model load.
- On 30 s of digital silence it still answers `en`, with `p = 0.37`.
- **`-ot` is ignored by `-dl`**: detection always reads the first 30 s. A file
  of 30 s silence followed by speech gives `p = 0.32` at `-ot 0` and
  `-ot 30000` alike.

So low-confidence answers must be discarded, and windows must be cut out of the
audio by us, not selected with `-ot`.

## Algorithm

1. **Windows.** For each track's 16 kHz wav of duration `d` seconds:
   `d <= 30` → one window starting at 0 covering the whole track. Otherwise
   starts at `f × d` for `f` in `0.1, 0.3, 0.5, 0.7, 0.9`, floored to whole
   seconds, each clamped to `d − 30`, duplicates removed, each 30 s long.
2. **Detect.** For each window: write it to a temp wav, run
   `whisper-cli -m <multilingualModel> -l auto -dl -f <window>`, parse the
   `auto-detected language: <code> (p = <float>)` line. A window whose run
   fails or whose stderr has no such line contributes nothing.
3. **Vote.** Pool results from all tracks. Drop `p < 0.5`. Sum `p` per code;
   highest sum wins; ties go to the alphabetically first code. Confidence
   reported = mean `p` of the winner's surviving windows. No survivors → no
   result.

Cost: at most 5 windows × 2 tracks = 10 calls, ~17 s, against minutes of
transcription.

## Components

**`LanguageDetector`** (new, `Sources/HearingAidCore/LanguageDetector.swift`)
- `struct Detection: Equatable { code: String; confidence: Double }`
- `static let windowSeconds = 30.0`, `static let minConfidence = 0.5`
- `static func windowStarts(duration: Double) -> [Double]` — pure, step 1.
- `static func parse(stderr: String) -> Detection?` — pure, step 2's parse;
  `confidence` holds that window's `p`.
- `static func decide(_ results: [Detection]) -> Detection?` — pure, step 3.
- `init(config: Config, log:)`; `func detect(wavs: [URL]) -> Detection?` —
  cuts windows into a fresh temp directory (removed afterwards), runs whisper,
  votes. Never throws. Logs and returns `nil` if `config.multilingualModel` is
  missing.
- whisper stderr goes to a temp file, not a `Pipe`, matching `Transcriber`.

**`AudioProcessing.extractWindow(source:start:seconds:dest:)`** — copies
`seconds` of audio starting at `start` from a 16 kHz wav into `dest`, same
format; clamps at end of file.

**`PostProcessor`**
- `static func detectedConfig(_ config: Config, detected: Detection?) -> Config`
  — pure. `nil` or `en` → `config` with `language = "en"`; otherwise
  `effectiveConfig(config, language: code)`.
- `process` reorders into three phases: (1) prepare every track's `.16k.wav`
  (reuse or downsample, as today); (2) if `language == nil` and
  `config.language == "auto"`, run `LanguageDetector.detect` on those wavs and
  pick the config with `detectedConfig`; otherwise today's
  `effectiveConfig(config, language:)`; (3) transcribe each track with that
  config, deleting each `.16k.wav` and `.json` after use as today.
- Logs `language: ru (confidence 0.94)` or
  `language: none detected — transcribing as English`.
- `meta.json`: `model` and `language` record the config actually used (as
  today). When detection ran, also `"detectedLanguage"`:
  `{"code": "ru", "confidence": 0.94}`, or `{"code": null}` when nothing was
  confident — including when the multilingual model is missing. Absent when an
  explicit language skipped detection.

Applies equally to the end of a live session, `process` recovery, and both
layouts (dual, room).

## Errors

All fall back to English and log; none fail the recording:
- multilingual model missing → detection skipped;
- whisper non-zero exit or unparseable stderr on a window → window ignored;
- window extraction fails → window ignored.

## Testing

`swift run HearingAidTests`. whisper itself is not unit-tested, as today.

- `windowStarts`: `d = 10` → `[0]`; `d = 30` → `[0]`; `d = 100` →
  `[10, 30, 50, 70]` (0.9·100 = 90 clamps to 70, deduped); `d = 1000` →
  `[100, 300, 500, 700, 900]`.
- `parse`: the real line above → `en`, 0.961002; a line without the marker →
  `nil`; empty string → `nil`.
- `decide`: all `p < 0.5` → `nil`; `[] ` → `nil`; mixed codes → highest sum
  wins; tie → alphabetical; confidence is the winner's mean.
- `extractWindow`: from a 100 s silent wav, start 10 s, 30 s → 30 s file;
  start 90 s, 30 s → 10 s file (clamped).
- `detectedConfig`: `nil` → `whisperModel`, `en`; `en` → same; `ru` →
  `multilingualModel`, `ru`.

Manual: a real Russian recording through `process` → Russian `transcript.md`,
`meta.json` shows `detectedLanguage.code = "ru"`; an English one stays on
`base.en`.

## Out of scope

- Per-track languages.
- Language switching mid-recording.
