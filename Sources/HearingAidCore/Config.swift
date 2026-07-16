import Foundation

public struct Config: Codable, Equatable, Sendable {
    public var baseDir: String
    public var whisperBinary: String
    public var whisperModel: String
    public var language: String
    public var audioFormat: String

    public static let `default` = Config(
        baseDir: "~/Recordings",
        whisperBinary: "/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/build/bin/whisper-cli",
        whisperModel: "/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/models/ggml-base.en.bin",
        language: "auto",
        audioFormat: "m4a"
    )

    public var expandedBaseDir: URL {
        URL(fileURLWithPath: (baseDir as NSString).expandingTildeInPath, isDirectory: true)
    }

    public static func load() -> Config {
        guard let data = try? Data(contentsOf: Paths.configPath),
              let c = try? JSONDecoder().decode(Config.self, from: data) else {
            return .default
        }
        return c
    }

    public func save() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Paths.configPath)
    }
}
