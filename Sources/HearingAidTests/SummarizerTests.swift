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
