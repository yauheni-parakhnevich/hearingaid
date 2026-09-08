# Second-language transcription — design

**Date:** 2026-09-08
**Status:** approved

## Problem

Meetings are sometimes in Russian. `hearingaid process` transcribes with
`ggml-base.en.bin`, an English-only model, and produces `transcript.md`.
Re-running the folder to get a Russian transcript is impossible: there is no way
to pick a language, and a second run would overwrite the first transcript.

Passing `-l ru` to the current model does not fail — it prints

    main: WARNING: model is not multilingual, ignoring language and translation options

and transcribes Russian speech as English. Silence, not an error.

## Rule

One rule, no special cases:

- `--language <code>` given → multilingual model, `transcript_<CODE>.md`, `meta_<CODE>.json`
- not given → unchanged behavior: config defaults, `transcript.md`, `meta.json`

`--language ru` → `transcript_RU.md`. `--language de` → `transcript_DE.md`. No
English-versus-other branching.

## Why re-running is already safe

The first run archives the raw wavs to m4a and deletes them. `resolveSource`
then resolves the track to `.m4a`, and the archive loop already skips `.m4a`
sources (`PostProcessor.swift`). A second pass reads the m4a, writes new files,
and touches nothing that exists. No change needed for idempotence.

## Components

### `Config`

Gains `multilingualModel: String`, defaulting to `ggml-large-v3-turbo.bin`
alongside the existing model.

`Config.load()` is `try? decode(...) else return .default`. A new required field
would make every **existing** config.json fail to decode and silently reset
every other setting. So `Config` needs a custom `init(from:)` that fills missing
keys from `.default` rather than failing. This is the highest-risk part of the
change and gets its own test.

### `PostProcessor`

`init(config:language:log:)` takes `language: String?`. From that one optional it
derives:

| | `language == nil` | `language == "ru"` |
|---|---|---|
| whisper model | `config.whisperModel` | `config.multilingualModel` |
| whisper `-l` | `config.language` | `"ru"` |
| transcript | `transcript.md` | `transcript_RU.md` |
| meta | `meta.json` | `meta_RU.json` |
| header | `Recording — <stamp>` | `Recording — <stamp> (ru)` |

Filenames stay inside the type that owns them; the caller passes one parameter.

Rejected alternatives: mutating a copy of `Config` in the CLI (the transcript
*filename* is not a config concern, so the name would travel separately anyway);
a `TranscriptVariant` value type (YAGNI at one field).

### `ProcessCommand`

- `--language <code>` option.
- Requires at least one explicit folder argument. Bare
  `hearingaid process --language ru` errors rather than re-transcribing every
  recording with a 1.6 GB model. Matches the request: re-run one recording.
- Validates `config.multilingualModel` exists on disk before running, and names
  the `download-ggml-model.sh` command if it does not. A wrong-language
  transcript is worse than a refusal.

## Testing

- `Config` decodes JSON lacking `multilingualModel` → default filled, every other
  field preserved
- output naming: `nil` → `transcript.md` / `meta.json`; `"ru"` →
  `transcript_RU.md` / `meta_RU.json`
- model selection: `nil` → `whisperModel`; `"ru"` → `multilingualModel`
- `--language` with no folder argument → validation error
- missing multilingual model → error naming the download command

Whisper itself stays untested, as today — it needs the binary and a 1.6 GB model.

## Verification

Download `ggml-large-v3-turbo.bin`, re-run `2026-09-04_14-04-30` with
`--language ru`, confirm `transcript_RU.md` is Russian and `transcript.md` is
untouched.
