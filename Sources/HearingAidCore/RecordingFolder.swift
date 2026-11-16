import Foundation

/// Naming and on-disk state of a recording folder. Split out from
/// `RecordingSession` because `process` needs the inverse mapping (name → date)
/// and the completeness checks without touching capture.
public enum RecordingFolder {
    /// Which tracks a recording holds. A mic-only recording hears the whole
    /// room, so its one track is `room`, not `you` — and the file name alone
    /// records the mode, which is what lets `process` recover it later.
    public enum Layout: Equatable, Sendable {
        case dual, room

        /// The layout's tracks, in transcript order.
        public var tags: [String] {
            switch self {
            case .dual: return ["you", "others"]
            case .room: return ["room"]
            }
        }
    }

    private static let allTags = Layout.dual.tags + Layout.room.tags

    /// A raw wav or archived m4a exists for `tag`. Intermediates don't count.
    private static func hasTrack(_ folder: URL, _ tag: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent("\(tag).raw.wav").path)
            || fm.fileExists(atPath: folder.appendingPathComponent("\(tag).m4a").path)
    }

    /// `.room` when a room track exists, `.dual` otherwise. Deliberately not
    /// inferred from a missing `others` track: that would turn a failed system
    /// capture into a silently one-sided transcript.
    public static func layout(of folder: URL) throws -> Layout {
        guard hasTrack(folder, "room") else { return .dual }
        if Layout.dual.tags.contains(where: { hasTrack(folder, $0) }) {
            throw PostProcessorError.mixedLayout(folder.path)
        }
        return .room
    }

    private static var stampFormatter: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }

    public static func name(_ date: Date) -> String {
        stampFormatter.string(from: date)
    }

    /// Inverse of `name(_:)`. The regex guard is load-bearing: `DateFormatter`
    /// happily ignores trailing characters, so "2026-08-06_11-03-52-extra"
    /// would otherwise parse.
    public static func date(fromName name: String) -> Date? {
        guard name.range(of: "^\\d{4}-\\d{2}-\\d{2}_\\d{2}-\\d{2}-\\d{2}$",
                         options: .regularExpression) != nil else { return nil }
        return stampFormatter.date(from: name)
    }

    public static func headerStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    /// When the recording started, per its folder name; falls back to the
    /// folder's creation date for a folder the user renamed.
    public static func startedAt(of folder: URL) -> Date {
        if let d = date(fromName: folder.lastPathComponent) { return d }
        let attrs = try? FileManager.default.attributesOfItem(atPath: folder.path)
        return (attrs?[.creationDate] as? Date) ?? Date()
    }

    /// True if any track still has audio worth transcribing. Intermediate
    /// `.16k.wav` files don't count — they're derived, and a folder holding
    /// only those has nothing to recover.
    public static func hasAudio(_ folder: URL) -> Bool {
        allTags.contains { hasTrack(folder, $0) }
    }

    /// A folder that holds audio but never produced a transcript.
    public static func isIncomplete(_ folder: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue
        else { return false }
        guard !fm.fileExists(atPath: folder.appendingPathComponent("transcript.md").path)
        else { return false }
        return hasAudio(folder)
    }

    /// Every incomplete recording under `baseDir`, oldest name first.
    public static func scanIncomplete(baseDir: URL) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])
        return entries
            .filter { isIncomplete($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
