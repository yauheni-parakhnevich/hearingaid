# Meeting Summaries Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every finished recording gets an English `summary.md` meeting note, written by `claude -p` from `transcript.md`, in the structure of the user's Obsidian coaching notes.

**Architecture:** A standalone `Summarizer` (prompt, argument list, target scan, and one `claude -p` run) backs a new `hearingaid summarize [folders] [--force]` command. The daemon spawns that command detached after `stop`; `process` calls the summarizer inline. `PostProcessor` is untouched. Summaries never fail or delay a recording.

**Tech Stack:** Swift 6, swift-argument-parser, Foundation `Process`, Claude Code CLI (`claude -p`). Tests: `swift run HearingAidTests` (NOT `swift test`).

**Spec:** `docs/superpowers/specs/2026-11-17-meeting-summaries-design.md`

**Test harness notes:**
- Suites are plain functions `func xxxTests()` calling `suite("name") { ... }`, registered in `Sources/HearingAidTests/main.swift` before `finishTests()`.
- Assertions: `expect(cond, "msg")`, `expectEqual(actual, expected, "msg")`.
- Fixtures (`Sources/HearingAidTests/Fixtures.swift`): `makeTempDir()`, `makeFolder(in:named:files:)` (placeholder files).

**Measured facts** (spec): `claude -p` authenticates with launchd's env (`HOME USER LOGNAME SHELL TMPDIR PATH=/usr/bin:/bin:/usr/sbin:/sbin`); these flags keep it hermetic from the user's hooks/plugins: `--setting-sources project` (cwd = empty dir), `--strict-mcp-config`, `--tools ""`, `--system-prompt`, `--no-session-persistence`.

**Safety while the user may be recording:** never run `scripts/make-app.sh`, `hearingaid install`, the installed `hearingaid start/stop`, or `launchctl` without the user's go-ahead.

---

## File map

| File | Change |
| --- | --- |
| `Sources/HearingAidCore/Config.swift` | `summarize`, `claudeBinary`, `summaryModel` |
| `Sources/HearingAidCore/Summarizer.swift` | **new** — prompt, arguments, targets, `summarize(folder:)` |
| `Sources/hearingaid/HearingAid.swift` | `summarize` command, shared folder helpers, inline summary in `process`, detached spawn in daemon |
| `Sources/HearingAidTests/ConfigTests.swift` | new-key suite |
| `Sources/HearingAidTests/SummarizerTests.swift` | **new** |
| `Sources/HearingAidTests/main.swift` | register `summarizerTests()` |
| `README.md` | privacy line, summaries, command, config |

---

### Task 1: Config keys

**Files:**
- Modify: `Sources/HearingAidCore/Config.swift`
- Test: `Sources/HearingAidTests/ConfigTests.swift`

- [ ] **Step 1: Write the failing test**

Append inside `configTests()`:

```swift
    suite("Config summary keys") {
        let d = Config.default
        expectEqual(d.summarize, true, "summaries on by default")
        expectEqual(d.claudeBinary, "~/.local/bin/claude")
        expectEqual(d.summaryModel, "opus")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        expectEqual(d.expandedClaudeBinary, home + "/.local/bin/claude")

        // A config.json written before these keys existed keeps everything else.
        let older = #"{"baseDir": "~/Meetings", "language": "en"}"#
        let c = try JSONDecoder().decode(Config.self, from: Data(older.utf8))
        expectEqual(c.baseDir, "~/Meetings")
        expectEqual(c.summarize, true)
        expectEqual(c.summaryModel, "opus")

        let off = #"{"summarize": false, "summaryModel": "sonnet"}"#
        let o = try JSONDecoder().decode(Config.self, from: Data(off.utf8))
        expectEqual(o.summarize, false, "summarize: false is honoured")
        expectEqual(o.summaryModel, "sonnet")
        expectEqual(try JSONDecoder().decode(Config.self, from: try JSONEncoder().encode(o)), o,
                    "round-trips")
    }
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error `value of type 'Config' has no member 'summarize'`.

- [ ] **Step 3: Implement**

In `Sources/HearingAidCore/Config.swift`:

Add stored properties after `audioFormat`:

```swift
    /// Write an English `summary.md` with `claude -p` after each recording.
    /// Sends the transcript to Anthropic — the one thing that leaves the machine.
    public var summarize: Bool
    public var claudeBinary: String
    public var summaryModel: String
```

Add to `default` (after `audioFormat: "m4a"`, keeping the comma rules valid):

```swift
        audioFormat: "m4a",
        summarize: true,
        claudeBinary: "~/.local/bin/claude",
        summaryModel: "opus"
```

In `init(from:)`, after `audioFormat = try value(.audioFormat, d.audioFormat)`:

```swift
        summarize = try c.decodeIfPresent(Bool.self, forKey: .summarize) ?? d.summarize
        claudeBinary = try value(.claudeBinary, d.claudeBinary)
        summaryModel = try value(.summaryModel, d.summaryModel)
```

Replace the memberwise `init(baseDir:whisperBinary:whisperModel:multilingualModel:language:audioFormat:)` with one whose new parameters default, so existing callers compile unchanged:

```swift
    public init(baseDir: String, whisperBinary: String, whisperModel: String,
                multilingualModel: String, language: String, audioFormat: String,
                summarize: Bool = true, claudeBinary: String = "~/.local/bin/claude",
                summaryModel: String = "opus") {
        self.baseDir = baseDir
        self.whisperBinary = whisperBinary
        self.whisperModel = whisperModel
        self.multilingualModel = multilingualModel
        self.language = language
        self.audioFormat = audioFormat
        self.summarize = summarize
        self.claudeBinary = claudeBinary
        self.summaryModel = summaryModel
    }
```

Add after `expandedBaseDir`:

```swift
    public var expandedClaudeBinary: String {
        (claudeBinary as NSString).expandingTildeInPath
    }
```

`CodingKeys` is synthesized from the stored properties, so `.summarize`, `.claudeBinary`, `.summaryModel` exist automatically.

- [ ] **Step 4: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/Config.swift Sources/HearingAidTests/ConfigTests.swift
git commit -m "feat: config keys for meeting summaries"
```

---

### Task 2: `Summarizer` prompt, arguments, targets

**Files:**
- Create: `Sources/HearingAidCore/Summarizer.swift`
- Create: `Sources/HearingAidTests/SummarizerTests.swift`
- Modify: `Sources/HearingAidTests/main.swift`

- [ ] **Step 1: Write the failing tests**

Create `Sources/HearingAidTests/SummarizerTests.swift`:

```swift
import Foundation
import HearingAidCore

func summarizerTests() {
    suite("Summarizer.arguments") {
        let a = Summarizer.arguments(model: "opus")
        expectEqual(a.first, "-p")
        func follows(_ flag: String, _ value: String) -> Bool {
            guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return false }
            return a[i + 1] == value
        }
        expect(follows("--model", "opus"), "model passed through: \(a)")
        expect(follows("--tools", ""), "no tools")
        expect(follows("--setting-sources", "project"), "user hooks and plugins excluded")
        expect(a.contains("--strict-mcp-config"), "no MCP servers")
        expect(a.contains("--no-session-persistence"), "no saved sessions")
        expect(follows("--system-prompt", Summarizer.prompt), "prompt replaces the default")
    }

    suite("Summarizer.prompt") {
        let p = Summarizer.prompt
        expect(p.contains("English"), "always English")
        expect(p.contains("Never mention"), "forbids mentioning the source")
        for section in ["## Meeting Date:", "## Executive Summary", "## Summary",
                        "## Key Decisions / Agreements", "## Action Items",
                        "| Owner | Action |", "## Risks / Dependencies", "## Open Questions"] {
            expect(p.contains(section), "prompt names \(section)")
        }
    }

    suite("Summarizer.targets") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        try makeFolder(in: base, named: "2026-01-02_10-00-00",
                       files: ["transcript.md", "you.m4a", "others.m4a"])
        try makeFolder(in: base, named: "2026-01-01_10-00-00",
                       files: ["transcript.md", "room.m4a"])
        try makeFolder(in: base, named: "2026-01-03_10-00-00",
                       files: ["transcript.md", "summary.md"])
        try makeFolder(in: base, named: "2026-01-04_10-00-00", files: ["you.raw.wav"])
        let active = try makeFolder(in: base, named: "2026-01-05_10-00-00",
                                    files: ["transcript.md"])

        let names = { (urls: [URL]) in urls.map(\.lastPathComponent) }
        expectEqual(names(try Summarizer.targets(baseDir: base, active: active.path, force: false)),
                    ["2026-01-01_10-00-00", "2026-01-02_10-00-00"],
                    "finished and unsummarized, sorted; unfinished and active skipped")
        expectEqual(names(try Summarizer.targets(baseDir: base, active: active.path, force: true)),
                    ["2026-01-01_10-00-00", "2026-01-02_10-00-00", "2026-01-03_10-00-00"],
                    "force redoes summarized folders too")
        expectEqual(names(try Summarizer.targets(baseDir: base, active: nil, force: false)),
                    ["2026-01-01_10-00-00", "2026-01-02_10-00-00", "2026-01-05_10-00-00"],
                    "nothing active")
    }
}
```

In `Sources/HearingAidTests/main.swift`, add `summarizerTests()` on its own line directly before `finishTests()`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift run HearingAidTests`
Expected: compile error `cannot find 'Summarizer' in scope`.

- [ ] **Step 3: Implement**

Create `Sources/HearingAidCore/Summarizer.swift`:

```swift
import Foundation

public enum SummarizerError: Error, CustomStringConvertible {
    case noTranscript(String)
    case claudeFailed(Int32, String)
    case emptySummary

    public var description: String {
        switch self {
        case .noTranscript(let path): return "no transcript.md in \(path)"
        case .claudeFailed(let status, let tail): return "claude exited \(status): \(tail)"
        case .emptySummary: return "claude returned an empty summary"
        }
    }
}

/// Turns a recording's `transcript.md` into an English meeting note,
/// `summary.md`, by running `claude -p`. The only step that sends anything off
/// the machine, so it is kept apart from capture and transcription and never
/// allowed to fail them.
public struct Summarizer {
    public static let summaryName = "summary.md"

    /// System prompt. The structure mirrors the user's hand-written meeting
    /// notes; the transcript itself arrives on stdin.
    public static let prompt = """
    You turn a meeting log into a meeting note.

    Always write in English, whatever language the meeting was held in.

    The input starts with a header line `# Recording — YYYY-MM-DD HH:MM`; take \
    the meeting date from it. Each following line is one utterance, labelled \
    `You` or `Others`. `You` is the author of the note; `Others` is everyone \
    else in the meeting. Refer to people by their role (the team, the coach, \
    the client, the author) and by name only where the conversation names them. \
    Never use the labels `You` or `Others`.

    Output only the markdown note, with no preamble, in exactly this structure. \
    Omit any section that would be empty.

    # <a short title naming the meeting's main topic>
    ## Meeting Date: YYYY-MM-DD

    ## Executive Summary
    One or two paragraphs: what the meeting was about, what was concluded, and \
    what happens next.

    ## Summary
    The session covered:
    - <topic>;
    - <topic>.

    ## <Topic>
    One section per substantive subject, in the order discussed. Use short \
    prose and bullet lists, and put key phrases in **bold**.

    ## Key Decisions / Agreements
    - <decision>

    ## Action Items
    | Owner | Action |
    |---|---|
    | <owner> | <action> |

    ## Risks / Dependencies
    - **<short label>:** <explanation>

    ## Open Questions
    - <question>

    Never mention transcripts, transcription, recordings, audio, speech \
    recognition, or the quality of the source material. Silently ignore filler, \
    garbled fragments, and repeated or nonsensical phrases such as subtitle \
    credits. Do not invent facts, owners, or dates the conversation does not \
    support; when an owner is not clear, use the most specific role that is.
    """

    /// The `claude` command line, minus the binary. Every flag here keeps the
    /// run hermetic from the user's own Claude Code setup: no user hooks or
    /// plugins (`--setting-sources project` from an empty directory), no MCP
    /// servers, no tools, no saved session, and our prompt instead of the default.
    public static func arguments(model: String) -> [String] {
        ["-p", "--model", model,
         "--setting-sources", "project",
         "--strict-mcp-config",
         "--tools", "",
         "--no-session-persistence",
         "--system-prompt", prompt]
    }

    /// Finished recordings under `baseDir` that still need a summary: they have
    /// `transcript.md` and, unless `force`, no `summary.md`. The folder being
    /// recorded into (`active`) is never included. Sorted by name, i.e. by date.
    public static func targets(baseDir: URL, active: String?, force: Bool) throws -> [URL] {
        let fm = FileManager.default
        let activePath = active.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        return try fm.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: [.isDirectoryKey],
                                          options: [.skipsHiddenFiles])
            .filter { folder in
                guard folder.standardizedFileURL.path != activePath else { return false }
                guard fm.fileExists(atPath: folder.appendingPathComponent("transcript.md").path)
                else { return false }
                return force || !fm.fileExists(atPath: folder.appendingPathComponent(summaryName).path)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    let config: Config
    let log: (String) -> Void

    public init(config: Config, log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        self.log = log
    }
}
```

- [ ] **Step 4: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/Summarizer.swift Sources/HearingAidTests/SummarizerTests.swift Sources/HearingAidTests/main.swift
git commit -m "feat: summary prompt, claude arguments and target scan"
```

---

### Task 3: `Summarizer.summarize(folder:)`

Runs `claude`; not unit-tested (as with whisper). Verified by build here and for real in Task 7.

**Files:**
- Modify: `Sources/HearingAidCore/Summarizer.swift`

- [ ] **Step 1: Implement**

Append inside `public struct Summarizer { ... }`, after `init`:

```swift
    /// Writes `summary.md` for `folder`, or throws. Never writes a partial
    /// file: the summary lands atomically only after `claude` succeeded, so a
    /// failed folder is simply picked up again by the next `summarize`.
    public func summarize(folder: URL) throws {
        let fm = FileManager.default
        let transcript = folder.appendingPathComponent("transcript.md")
        guard fm.fileExists(atPath: transcript.path) else {
            throw SummarizerError.noTranscript(folder.path)
        }

        // An empty working directory: `--setting-sources project` then finds no
        // project settings, so nothing but our flags shapes the run.
        let work = fm.temporaryDirectory
            .appendingPathComponent("hearingaid-summary-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let outURL = work.appendingPathComponent("out.md")
        let errURL = work.appendingPathComponent("err.log")
        fm.createFile(atPath: outURL.path, contents: nil)
        fm.createFile(atPath: errURL.path, contents: nil)

        // Files, not Pipes: a long summary on an undrained Pipe would block
        // the child, exactly the failure Transcriber documents.
        let input = try FileHandle(forReadingFrom: transcript)
        let out = try FileHandle(forWritingTo: outURL)
        let err = try FileHandle(forWritingTo: errURL)
        defer { try? input.close(); try? out.close(); try? err.close() }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.expandedClaudeBinary)
        proc.arguments = Summarizer.arguments(model: config.summaryModel)
        proc.currentDirectoryURL = work
        proc.standardInput = input
        proc.standardOutput = out
        proc.standardError = err

        log("summarizing with \(config.summaryModel)")
        try proc.run()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            let text = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
            let tail = text.split(separator: "\n").suffix(3).joined(separator: " | ")
            throw SummarizerError.claudeFailed(proc.terminationStatus, tail)
        }
        let summary = ((try? String(contentsOf: outURL, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { throw SummarizerError.emptySummary }

        try (summary + "\n").write(to: folder.appendingPathComponent(Summarizer.summaryName),
                                   atomically: true, encoding: .utf8)
        log("wrote \(Summarizer.summaryName)")
    }
```

- [ ] **Step 2: Build and run tests**

Run: `swift build && swift run HearingAidTests`
Expected: build succeeds; `N/N checks passed`.

- [ ] **Step 3: Commit**

```bash
git add Sources/HearingAidCore/Summarizer.swift
git commit -m "feat: write summary.md with claude -p"
```

---

### Task 4: `hearingaid summarize` and inline summary in `process`

**Files:**
- Modify: `Sources/hearingaid/HearingAid.swift`

- [ ] **Step 1: Hoist the folder helpers out of `ProcessCommand`**

Both commands need them. Delete `private func activeFolderPath()` and the folder-argument half of `private func resolveTargets(config:active:)` from `ProcessCommand`, and add these at file level (outside any type), directly above `struct ProcessCommand`:

```swift
/// The folder the daemon is recording into, if any. A daemon that isn't
/// running means nothing is active, so an unreachable socket is not an error.
func activeFolderPath() -> String? {
    guard let reply = try? ControlClient.send(.status, socketPath: Paths.socketPath),
          reply.state == "recording", let folder = reply.folder else { return nil }
    return URL(fileURLWithPath: folder).standardizedFileURL.path
}

/// Folder arguments as URLs. Missing folders and the one being recorded right
/// now are refused outright rather than skipped, since the user named them.
func resolveFolderArguments(_ folders: [String], active: String?) throws -> [URL] {
    try folders.map { arg in
        let url = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath)
            .standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ValidationError("no such folder: \(url.path)")
        }
        guard url.path != active else {
            throw ValidationError("\(url.lastPathComponent) is being recorded right now — stop first")
        }
        return url
    }
}
```

Then `ProcessCommand.resolveTargets` becomes:

```swift
    private func resolveTargets(config: Config, active: String?) throws -> [URL] {
        guard !folders.isEmpty else {
            return try RecordingFolder.scanIncomplete(baseDir: config.expandedBaseDir)
                .filter { $0.standardizedFileURL.path != active }
        }
        return try resolveFolderArguments(folders, active: active)
    }
```

Run: `swift build` → succeeds (pure refactor).

- [ ] **Step 2: Inline summary in `process`**

In `ProcessCommand.run()`, directly after `print("done: \(folder.path)")`, add:

```swift
                // A language pass writes transcript_XX.md; the summary follows
                // transcript.md only. Its failure never fails the folder.
                if config.summarize && languageOverride == nil {
                    do {
                        try Summarizer(config: config, log: { print("  \($0)") })
                            .summarize(folder: folder)
                    } catch {
                        FileHandle.standardError.write(Data("  summary failed: \(error)\n".utf8))
                    }
                }
```

- [ ] **Step 3: The `summarize` command**

Add after `struct ProcessCommand { ... }`:

```swift
struct SummarizeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "summarize",
        abstract: "Write an English summary.md for recordings, using claude -p.",
        discussion: "Sends each transcript to Anthropic. Runs even when \"summarize\" "
            + "is false in the config, since it was asked for explicitly.")

    @Argument(help: "Recording folders to summarize, even if they already have a summary. "
        + "Default: every finished recording without one.")
    var folders: [String] = []

    @Flag(name: .long, help: "With no folders: redo recordings that already have a summary.")
    var force = false

    func run() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let config = Config.load()
        let active = activeFolderPath()
        let targets = folders.isEmpty
            ? try Summarizer.targets(baseDir: config.expandedBaseDir, active: active, force: force)
            : try resolveFolderArguments(folders, active: active)

        guard !targets.isEmpty else {
            print("nothing to summarize")
            return
        }
        var failed = 0
        for folder in targets {
            print(folder.lastPathComponent)
            do {
                try Summarizer(config: config, log: { print("  \($0)") }).summarize(folder: folder)
            } catch {
                failed += 1
                FileHandle.standardError.write(Data("  failed: \(error)\n".utf8))
            }
        }
        if failed > 0 { throw ExitCode.failure }
    }
}
```

Register it: in `HearingAid.configuration.subcommands`, add `SummarizeCommand.self` after `ProcessCommand.self`.

- [ ] **Step 4: Build, test, check help**

Run: `swift build && swift run HearingAidTests && .build/debug/hearingaid summarize --help`
Expected: build succeeds; `N/N checks passed`; help shows `summarize [<folders> ...] [--force]` with the texts above. (`--help` does not contact the daemon or `claude`.)

- [ ] **Step 5: Commit**

```bash
git add Sources/hearingaid/HearingAid.swift
git commit -m "feat: hearingaid summarize, and summaries after process"
```

---

### Task 5: Detached summary after `stop`

**Files:**
- Modify: `Sources/hearingaid/HearingAid.swift` (`DaemonState`)

- [ ] **Step 1: Spawn after a successful stop**

In `DaemonState.handle`, in the `.stop` branch, change the success path to:

```swift
                let folder = try runBlocking { try await s.finish() }
                session = nil
                if config.summarize { spawnSummary(folder: folder) }
                return Reply(ok: true, state: "idle", message: "saved: \(folder.path)")
```

Add to `DaemonState`:

```swift
    /// Starts `hearingaid summarize <folder>` and does not wait for it: an Opus
    /// summary takes minutes, and holding the lock that long would block the
    /// next `start`. Output joins the daemon's log. A failure here is logged,
    /// never surfaced — the recording is already safe on disk.
    private func spawnSummary(folder: URL) {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let logURL = LaunchAgent.logURL
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        do {
            let log = try FileHandle(forWritingTo: logURL)
            log.seekToEndOfFile()
            let p = Process()
            p.executableURL = exe
            p.arguments = ["summarize", folder.path]
            p.standardOutput = log
            p.standardError = log
            try p.run()
        } catch {
            FileHandle.standardError.write(Data("summary spawn failed: \(error)\n".utf8))
        }
    }
```

The child asks the daemon for `status` (to skip an active folder). That cannot deadlock: `spawnSummary` returns immediately, the `.stop` handler replies, and only then does the single-threaded socket loop accept the child's connection — and by then `session` is `nil`, so the folder is not active.

- [ ] **Step 2: Build and run tests**

Run: `swift build && swift run HearingAidTests`
Expected: build succeeds; `N/N checks passed`.

- [ ] **Step 3: Commit**

```bash
git add Sources/hearingaid/HearingAid.swift
git commit -m "feat: summarize in the background after stop"
```

---

### Task 6: README

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Privacy line**

Replace

```markdown
Nothing leaves the machine — capture, transcription and merging all run locally.
```

with

```markdown
Capture, transcription and merging run locally. The one exception is the
meeting summary: each transcript is sent to Anthropic through `claude -p` to
write `summary.md`. Set `"summarize": false` to keep everything on the machine.
```

- [ ] **Step 2: Usage**

In the `## Usage` code block, after `hearingaid stop                  # stop, transcribe, merge, archive`, add:

```sh
hearingaid summarize             # summaries for every recording that lacks one
```

Add a section directly above `### Recovering unfinished recordings`:

````markdown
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
````

- [ ] **Step 3: Output tree and config**

In the `## Output` tree, add after the `transcript.md` line:

```
├── summary.md        # English meeting note, written by claude -p
```

In the `## Configuration` JSON block, add after `"audioFormat": "m4a"` (adding a comma to that line):

```json
  "summarize": true,
  "claudeBinary": "~/.local/bin/claude",
  "summaryModel": "opus"
```

- [ ] **Step 4: Commit**

```bash
git add README.md
git commit -m "docs: document meeting summaries"
```

---

### Task 7: Manual verification

- [ ] **Step 1: Summarize a copy of a Russian recording** (no audio work; safe while recording)

```bash
S=<scratchpad>/lang-check     # copies made during the language-detection check
.build/debug/hearingaid summarize "$S/ru"
cat "$S/ru/summary.md"
```

Expected: `summarizing with opus`, `wrote summary.md`. The note is in English, follows the structure (title, `## Meeting Date: 2026-…`, Executive Summary, Summary, topic sections, decisions, action table, risks, open questions), and never mentions transcripts, recordings, audio, `You`/`Others`, or subtitle credits.

Also check: `grep -iE "transcri|recording|audio|subtit|\bYou\b|Others" "$S/ru/summary.md"` → no hits (inspect any hit by eye; "you" as an ordinary word in a quote is fine).

- [ ] **Step 2: End to end through the daemon** — ONLY after the user confirms nothing is recording

```bash
scripts/make-app.sh && dist/hearingaid.app/Contents/MacOS/hearingaid install
hearingaid start --mic-only    # speak ~30 s
hearingaid stop                # returns as soon as the transcript is written
tail -f ~/Library/Logs/hearingaid.log   # "summarizing with opus" … "wrote summary.md"
```

Expected: `summary.md` appears in the folder within a few minutes.

- [ ] **Step 3: Backfill** — only with the user's go-ahead (sends 44 transcripts to Anthropic)

```bash
hearingaid summarize
```
