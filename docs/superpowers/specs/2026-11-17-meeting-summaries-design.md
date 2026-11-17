# Meeting summaries — design

**Date:** 2026-11-17
**Status:** approved

## Problem

A transcript is a long, noisy, often non-English log. The user's real output is a
structured English meeting note — today written by hand into the Obsidian vault
(`Coaching/` folder). Generate that note automatically for every recording.

## Rule

- Every finished recording gets `summary.md` in its folder: an English meeting
  note in the vault's structure, written by `claude -p` from `transcript.md`.
- On by default (`"summarize": true`). This sends the transcript to Anthropic;
  everything else stays local.
- The summary never mentions transcripts, recordings, speech recognition, audio
  quality, or speaker labels.
- Summarizing never fails or delays a recording.

## What `claude -p` actually needs (measured)

- Run with `env -i` (nothing but `HOME`, `PATH`): `Not logged in`. With the set
  launchd gives an agent — `HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`,
  `PATH=/usr/bin:/bin:/usr/sbin:/sbin` — it authenticates and works.
- The user has user-level hooks and plugins that inject instructions into every
  session. These flags keep the run hermetic (verified: the model reported no
  instructions beyond the system prompt):
  `--setting-sources project` (run from an empty directory), `--strict-mcp-config`,
  `--tools ""`, `--system-prompt <prompt>`, `--no-session-persistence`.

## Target format

Taken from the user's vault notes (`Coaching/AIRun/*/2026-*.md`), minus their
transcript sections:

```markdown
# <Topic title>
## Meeting Date: YYYY-MM-DD

## Executive Summary
<1–2 paragraphs: what was discussed and the outcome>

## Summary
The session covered:
- <topic>;
- ...

## <Topic section>            (one per subject, in discussion order)
<prose and bullets; key phrases in **bold**>

## Key Decisions / Agreements
- ...

## Action Items
| Owner | Action |
|---|---|
| ... | ... |

## Risks / Dependencies
- **<label>:** <text>

## Open Questions
- ...
```

Empty sections are omitted. Typical length 1.5–3k words for an hour.

## Components

**`Config`** — three keys, each defaulted by the existing missing-key fallback
so older `config.json` files keep every other setting:
- `summarize: Bool` — default `true`
- `claudeBinary: String` — default `~/.local/bin/claude` (tilde-expanded at use)
- `summaryModel: String` — default `opus`

`summarize` is the first non-`String` key; the decoder's fallback helper gains a
`Bool` variant.

**`Summarizer`** (new, `Sources/HearingAidCore/Summarizer.swift`)
- `static let prompt: String` — the system prompt (below).
- `static func arguments(model: String) -> [String]` — pure:
  `["-p", "--model", model, "--setting-sources", "project",
    "--strict-mcp-config", "--tools", "", "--no-session-persistence",
    "--system-prompt", prompt]`.
- `init(config: Config, log:)`; `func summarize(folder: URL) throws` — reads
  `transcript.md`, runs `claudeBinary` with `arguments`, transcript on stdin,
  working directory a fresh empty temp dir (removed afterwards), stdout and
  stderr to temp files (not Pipes, as in `Transcriber`). Non-zero exit → throws
  `SummarizerError.claudeFailed(status, stderr tail)`; empty stdout → throws
  `.emptySummary`; missing transcript → `.noTranscript`. On success writes
  `summary.md` atomically. Logs `summarizing with <model>` and `wrote summary.md`.
- `static func targets(baseDir: URL, active: String?, force: Bool) throws -> [URL]`
  — pure over the filesystem: folders under `baseDir` with `transcript.md` and
  (unless `force`) no `summary.md`, excluding `active`, sorted by name.

**Prompt** (system prompt; transcript on stdin):
- You turn a meeting log into a meeting note. Always write in English, whatever
  language the meeting was in.
- The header line `# Recording — YYYY-MM-DD HH:MM` gives the date.
- Use exactly the target format above; omit sections that would be empty;
  output only the markdown note, no preamble.
- Lines are labelled `You` and `Others`: `You` is the note's author. Refer to
  people by role (the team, the coach, the client) and by name only when the
  conversation names them; never use the labels.
- Never mention transcripts, transcription, recordings, audio, speech
  recognition, or the quality of the source. Silently ignore filler, garbled
  fragments, and repeated or nonsensical phrases (e.g. subtitle credits).
- Do not invent facts, owners, or dates that the conversation does not support.

**CLI `hearingaid summarize [folders] [--force]`**
- No folders: `Summarizer.targets(baseDir:active:force:)` — the backfill.
- Folders given: summarize each, even if `summary.md` exists; reject the
  active folder, as `process` does.
- Line-buffered stdout; per-folder failure printed to stderr, run continues,
  non-zero exit if any failed. Runs regardless of `config.summarize` (explicit
  request).

**Daemon** — after `finish()` succeeds and `config.summarize` is true: spawn
`<own executable> summarize <folder>` detached (`Process`, not waited on),
stdout/stderr appended to `~/Library/Logs/hearingaid.log`. The `stop` reply is
unchanged and not delayed. A spawn failure is logged, never returned.

**`process`** — after each folder succeeds, when `config.summarize` is true and
no `--language` was given: summarize inline; failure prints
`  summary failed: …` and does not count the folder as failed.

**README** — replace "Nothing leaves the machine" with: capture and
transcription are local; summaries send the transcript to Anthropic through
`claude -p`; `"summarize": false` turns that off. Document `summary.md`,
`summarize`, and the three config keys.

## Errors

None reach the recording. `claude` missing, not logged in, network failure,
non-zero exit, empty output → logged; no `summary.md` is written (never a
partial one), so the next bare `summarize` retries that folder.

## Testing

`swift run HearingAidTests`; `claude` itself is not unit-tested.

- `Config`: defaults for the three keys; JSON lacking them decodes with every
  other key kept; `summarize: false` round-trips.
- `Summarizer.arguments(model: "opus")`: contains `--model opus`,
  `--tools ""`, `--setting-sources project`, `--strict-mcp-config`,
  `--no-session-persistence`, and `--system-prompt` followed by `prompt`.
- `Summarizer.prompt`: requires English; forbids mentioning transcripts; names
  every section of the target format.
- `Summarizer.targets`: transcript and no summary → included; summary present →
  excluded unless `force`; no transcript → excluded; active folder → excluded;
  sorted by name.

Manual: summarize a copy of a Russian recording; check English, structure,
no mention of transcription; then one real `stop` to confirm the detached run
lands `summary.md` and its log lines.

## Out of scope

- Writing into the Obsidian vault.
- Per-project templates or titles.
- Summarizing `transcript_XX.md` variants.
