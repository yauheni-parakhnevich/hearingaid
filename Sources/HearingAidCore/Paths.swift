import Foundation

public enum Paths {
    public static var supportDir: URL {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/hearingaid", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
    public static var socketPath: String { supportDir.appendingPathComponent("hearingaidd.sock").path }
    public static var audioSocketPath: String { supportDir.appendingPathComponent("audio.sock").path }
    public static var configPath: URL { supportDir.appendingPathComponent("config.json") }
}
