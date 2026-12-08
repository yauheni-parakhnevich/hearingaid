import ArgumentParser
import Foundation
import HearingAidCore

@main
struct HearingAid: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hearingaid",
        abstract: "Headless meeting recorder + transcriber.",
        subcommands: [Start.self, Stop.self, Status.self, ProcessCommand.self,
                      SummarizeCommand.self, Install.self, Uninstall.self, Daemon.self]
    )
}

struct Daemon: ParsableCommand {
    func run() throws {
        let config = Config.load()
        // The live stream is best-effort: if audio.sock can't be served,
        // recording and transcription still work.
        let broadcaster = AudioBroadcaster(socketPath: Paths.audioSocketPath)
        do { try broadcaster.start() } catch {
            FileHandle.standardError.write(Data("live audio disabled: \(error)\n".utf8))
        }
        let state = DaemonState(config: config, broadcaster: broadcaster)
        let server = ControlServer(socketPath: Paths.socketPath) { cmd in state.handle(cmd) }
        try server.run()   // blocks forever (launchd keeps it alive)
    }
}

/// Serializes access to the single active session. Runs the async pipeline
/// synchronously on stop so the socket reply waits for completion.
final class DaemonState: @unchecked Sendable {
    private let config: Config
    private let broadcaster: AudioBroadcaster?
    private var session: RecordingSession?
    private let lock = NSLock()

    init(config: Config, broadcaster: AudioBroadcaster? = nil) {
        self.config = config; self.broadcaster = broadcaster
    }

    func handle(_ cmd: Command) -> Reply {
        lock.lock(); defer { lock.unlock() }
        switch cmd {
        case .start, .startMicOnly:
            let micOnly = cmd == .startMicOnly
            guard session == nil else { return Reply(ok: false, state: "recording", message: "already recording") }
            // Mic-only never touches system audio, so it never needs that permission.
            if !micOnly && !HearingAidCore.SystemAudioPermission.isAuthorized {
                HearingAidCore.SystemAudioPermission.request()
                guard HearingAidCore.SystemAudioPermission.isAuthorized else {
                    return Reply(ok: false, state: "idle",
                                 message: "system audio not authorized — grant hearingaid in System Settings > Privacy > Screen & System Audio Recording")
                }
            }
            do {
                let s = try RecordingSession(config: config, now: Date(), micOnly: micOnly,
                                             broadcaster: broadcaster)
                try s.start()
                session = s
                return Reply(ok: true, state: "recording",
                             message: micOnly ? "started (mic only)" : "started",
                             folder: s.folder.path)
            } catch {
                return Reply(ok: false, state: "idle", message: "start failed: \(error)")
            }
        case .stop:
            guard let s = session else { return Reply(ok: false, state: "idle", message: "not recording") }
            do {
                let folder = try runBlocking { try await s.finish() }
                session = nil
                if config.summarize { spawnSummary(folder: folder) }
                return Reply(ok: true, state: "idle", message: "saved: \(folder.path)")
            } catch {
                session = nil
                return Reply(ok: false, state: "idle", message: "stop failed: \(error)")
            }
        case .status:
            if let s = session {
                let elapsed = Int(Date().timeIntervalSince(s.startedAt))
                return Reply(ok: true, state: "recording",
                             message: "recording \(elapsed)s\(s.micOnly ? " (mic only)" : "")",
                             folder: s.folder.path)
            }
            return Reply(ok: true, state: "idle", message: "idle")
        }
    }

    /// Starts `hearingaid summarize <folder>` and does not wait for it: an Opus
    /// summary takes minutes, and holding the lock that long would block the
    /// next `start`. Output joins the daemon's log. A failure here is logged,
    /// never surfaced — the recording is already safe on disk.
    private func spawnSummary(folder: URL) {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        // O_APPEND, not FileHandle(forWritingTo:) + seek: launchd appends the
        // daemon's own output to this file too, and a fixed offset would make
        // the child overwrite those lines.
        let fd = open(LaunchAgent.logURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else {
            FileHandle.standardError.write(Data("summary spawn failed: cannot open log (errno \(errno))\n".utf8))
            return
        }
        let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // The child has its own copy once spawned. Close ours now: Foundation
        // only releases a Process's handles from a run loop, and this daemon
        // never runs one, so leaving it would leak an fd on every stop.
        defer { try? log.close() }
        do {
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
}

/// Box to carry the result out of the `Task` across the semaphore hand-off.
/// `@unchecked Sendable` (rather than a plain `nonisolated(unsafe)` local) is
/// needed under Swift 6.3's stricter "sending" checks: the compiler can't
/// prove `sem.wait()` happens-after the Task's write, so a captured `var`
/// still gets flagged even when marked `nonisolated(unsafe)`. Boxing the
/// result in its own reference type sidesteps that — we accept the same
/// "unsafe" tradeoff, just expressed as a type-level opt-out instead of a
/// variable-level one, since the semaphore *does* establish the ordering
/// we need at runtime, just not one the checker can see.
final class ResultBox<T>: @unchecked Sendable {
    var value: Result<T, Error>?
}

/// Runs an async operation to completion from a synchronous context. Both the
/// daemon's stop handler and `process` need this — `ParsableCommand.run()` and
/// the socket dispatch are alike synchronous.
func runBlocking<T>(_ op: sending @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task {
        do { box.value = .success(try await op()) } catch { box.value = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try box.value!.get()
}

/// Sends `cmd` to the daemon and prints the reply. Throwing `ExitCode.failure`
/// on a non-ok reply is the idiomatic ArgumentParser way to exit non-zero: it's
/// recognized specially by the parser's error handling and exits silently with
/// the given code instead of printing an "Error: ..." wrapper. Any other thrown
/// error (e.g. the daemon isn't running) propagates and ArgumentParser reports
/// it to stderr with a non-zero exit for us.
private func clientSend(_ cmd: Command) throws {
    let reply = try ControlClient.send(cmd, socketPath: Paths.socketPath)
    print(reply.message)
    if !reply.ok { throw ExitCode.failure }
}

struct Start: ParsableCommand {
    @Flag(name: .long, help: "Record the microphone only, for in-person meetings. Skips system audio and its permission; the transcript has no speaker labels.")
    var micOnly = false

    func run() throws { try clientSend(micOnly ? .startMicOnly : .start) }
}
struct Stop: ParsableCommand {
    func run() throws { try clientSend(.stop) }
}
struct Status: ParsableCommand {
    func run() throws { try clientSend(.status) }
}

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

/// Named `ProcessCommand` rather than `Process` so it doesn't shadow
/// `Foundation.Process`, which `shell()` below relies on.
struct ProcessCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "process",
        abstract: "Transcribe recordings whose processing never finished.")

    @Argument(help: "Recording folders to process. Default: every unfinished recording in the base dir.")
    var folders: [String] = []

    @Flag(name: .long, help: "List what would be processed, then exit.")
    var dryRun = false

    @Option(name: .long, help: ArgumentHelp(
        "Transcribe in this language instead of the configured one.",
        discussion: "Writes transcript_<CODE>.md and meta_<CODE>.json alongside the "
            + "existing transcript, and runs the multilingual model rather than the "
            + "English-only default. Needs explicit folders — e.g. --language ru."))
    var language: String?

    func run() throws {
        // This command runs for minutes per track. stdout is block-buffered when
        // it isn't a tty, which would hold every progress line until exit — and
        // lose them all if the run is interrupted. Line-buffer it so redirecting
        // to a log still shows progress live.
        setvbuf(stdout, nil, _IOLBF, 0)

        let config = Config.load()

        // A language pass re-transcribes folders that are already finished, so
        // it never sweeps the whole base dir the way a bare `process` does.
        var languageOverride: String?
        if let language {
            guard !folders.isEmpty else {
                throw ValidationError("--language needs the folders to re-transcribe, e.g."
                    + "\n  hearingaid process ~/Recordings/2026-09-04_14-04-30 --language ru")
            }
            languageOverride = try PostProcessor.prepareLanguage(language, config: config)
        }

        let active = activeFolderPath()
        let targets = try resolveTargets(config: config, active: active)

        guard !targets.isEmpty else {
            print("nothing to process")
            return
        }
        if dryRun {
            for t in targets { print(t.path) }
            return
        }

        // Whisper on a long track runs for minutes, so this stays in the CLI
        // process: routing it through the daemon would hold its lock and hang
        // `status` and `start` for the duration.
        let languageCode = languageOverride
        var failed = 0
        for folder in targets {
            print(folder.lastPathComponent)
            do {
                let startedAt = RecordingFolder.startedAt(of: folder)
                try runBlocking {
                    try await PostProcessor(config: config, language: languageCode,
                                            log: { print("  \($0)") })
                        .process(folder: folder, startedAt: startedAt)
                }
                print("done: \(folder.path)")
                // A language pass writes transcript_XX.md; the summary follows
                // transcript.md only. Its failure never fails the folder.
                if config.summarize && languageCode == nil {
                    do {
                        try Summarizer(config: config, log: { print("  \($0)") })
                            .summarize(folder: folder)
                    } catch {
                        FileHandle.standardError.write(Data("  summary failed: \(error)\n".utf8))
                    }
                }
            } catch {
                failed += 1
                FileHandle.standardError.write(Data("  failed: \(error)\n".utf8))
            }
        }
        if failed > 0 { throw ExitCode.failure }
    }

    private func resolveTargets(config: Config, active: String?) throws -> [URL] {
        guard !folders.isEmpty else {
            return try RecordingFolder.scanIncomplete(baseDir: config.expandedBaseDir)
                .filter { $0.standardizedFileURL.path != active }
        }
        return try resolveFolderArguments(folders, active: active)
    }
}

struct SummarizeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "summarize",
        abstract: "Write an English summary.md for recordings, using claude -p.",
        discussion: "Sends each transcript to Anthropic. Runs even when \"summarize\" "
            + "is false in the config, since it was asked for explicitly.")

    @Argument(help: "Recording folders to summarize, even if they already have a summary. Default: every finished recording without one.")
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
struct Install: ParsableCommand {
    func run() throws {
        // Resolve THIS binary's absolute path (expected to be the .app inner binary).
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().path
        if !exe.contains(".app/Contents/MacOS/") {
            FileHandle.standardError.write(Data((
                "warning: not running from a .app bundle — system-audio capture will be silent.\n" +
                "Build the bundle (scripts/make-app.sh) and run install from dist/hearingaid.app/Contents/MacOS/hearingaid\n"
            ).utf8))
        }
        let plist = LaunchAgent.plist(programPath: exe)
        try FileManager.default.createDirectory(
            at: LaunchAgent.plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try plist.write(to: LaunchAgent.plistURL, atomically: true, encoding: .utf8)

        let uid = getuid()
        _ = try? shell("/bin/launchctl", ["bootout", "gui/\(uid)", LaunchAgent.plistURL.path])
        try shell("/bin/launchctl", ["bootstrap", "gui/\(uid)", LaunchAgent.plistURL.path])
        print("installed launchd agent: \(LaunchAgent.label)")
        print("daemon binary: \(exe)")
        print("control it with:  \(exe) start | stop | status")
    }
}

struct Uninstall: ParsableCommand {
    func run() throws {
        let uid = getuid()
        _ = try? shell("/bin/launchctl", ["bootout", "gui/\(uid)", LaunchAgent.plistURL.path])
        try? FileManager.default.removeItem(at: LaunchAgent.plistURL)
        print("uninstalled launchd agent: \(LaunchAgent.label)")
    }
}

@discardableResult
func shell(_ path: String, _ args: [String]) throws -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    try p.run(); p.waitUntilExit()
    return p.terminationStatus
}
