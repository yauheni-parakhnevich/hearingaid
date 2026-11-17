import Foundation

public enum SummarizerError: Error, CustomStringConvertible {
    case noTranscript(String)
    case claudeFailed(Int32, String)
    case emptySummary
    case claudeMissing(String)

    public var description: String {
        switch self {
        case .noTranscript(let path): return "no transcript.md in \(path)"
        case .claudeFailed(let status, let tail): return "claude exited \(status): \(tail)"
        case .emptySummary: return "claude returned an empty summary"
        case .claudeMissing(let path):
            return "no claude executable at \(path) — set \"claudeBinary\" in config.json"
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

    /// Writes `summary.md` for `folder`, or throws. Never writes a partial
    /// file: the summary lands atomically only after `claude` succeeded, so a
    /// failed folder is simply picked up again by the next `summarize`.
    public func summarize(folder: URL) throws {
        let fm = FileManager.default
        let transcript = folder.appendingPathComponent("transcript.md")
        guard fm.fileExists(atPath: transcript.path) else {
            throw SummarizerError.noTranscript(folder.path)
        }
        guard fm.isExecutableFile(atPath: config.expandedClaudeBinary) else {
            throw SummarizerError.claudeMissing(config.expandedClaudeBinary)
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

        func tail(_ url: URL) -> String {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").suffix(3).joined(separator: " | ")
        }
        guard proc.terminationStatus == 0 else {
            // `claude -p` may report errors such as "Not logged in" on stdout.
            var message = tail(errURL)
            if message.isEmpty { message = tail(outURL) }
            throw SummarizerError.claudeFailed(proc.terminationStatus, message)
        }
        let summary = ((try? String(contentsOf: outURL, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { throw SummarizerError.emptySummary }

        try (summary + "\n").write(to: folder.appendingPathComponent(Summarizer.summaryName),
                                   atomically: true, encoding: .utf8)
        log("wrote \(Summarizer.summaryName)")
    }
}
