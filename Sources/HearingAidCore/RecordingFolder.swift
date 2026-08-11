import Foundation

/// Naming and on-disk state of a recording folder. Split out from
/// `RecordingSession` because `process` needs the inverse mapping (name → date)
/// and the completeness checks without touching capture.
public enum RecordingFolder {
    /// The two tracks every recording holds, in transcript order.
    public static let tags = ["you", "others"]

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
        let fm = FileManager.default
        return tags.contains { tag in
            fm.fileExists(atPath: folder.appendingPathComponent("\(tag).raw.wav").path)
                || fm.fileExists(atPath: folder.appendingPathComponent("\(tag).m4a").path)
        }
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
