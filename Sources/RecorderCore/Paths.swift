import Foundation

public enum Paths {
    public static var supportDir: URL {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/recorder", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
    public static var socketPath: String { supportDir.appendingPathComponent("recorderd.sock").path }
    public static var configPath: URL { supportDir.appendingPathComponent("config.json") }
}
