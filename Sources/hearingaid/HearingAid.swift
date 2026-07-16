import ArgumentParser
import HearingAidCore

@main
struct HearingAid: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hearingaid",
        abstract: "Headless meeting recorder + transcriber.",
        subcommands: [Start.self, Stop.self, Status.self, Install.self, Uninstall.self, Daemon.self, Spike.self]
    )
}

struct Start: ParsableCommand {
    func run() throws { print("start: not yet implemented") }
}
struct Stop: ParsableCommand {
    func run() throws { print("stop: not yet implemented") }
}
struct Status: ParsableCommand {
    func run() throws { print("status: not yet implemented") }
}
struct Install: ParsableCommand {
    func run() throws { print("install: not yet implemented") }
}
struct Uninstall: ParsableCommand {
    func run() throws { print("uninstall: not yet implemented") }
}
struct Daemon: ParsableCommand {
    func run() throws { print("daemon: not yet implemented") }
}
