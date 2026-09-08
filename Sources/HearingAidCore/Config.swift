import Foundation

public struct Config: Codable, Equatable, Sendable {
    public var baseDir: String
    public var whisperBinary: String
    public var whisperModel: String
    public var multilingualModel: String
    public var language: String
    public var audioFormat: String

    public static let `default` = Config(
        baseDir: "~/Recordings",
        whisperBinary: "/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/build/bin/whisper-cli",
        whisperModel: "/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/models/ggml-base.en.bin",
        multilingualModel: "/Users/Yauheni_Parakhnevich/Workspace/whisper.cpp/models/ggml-large-v3-turbo.bin",
        language: "auto",
        audioFormat: "m4a"
    )

    /// Fills every missing key from `.default` instead of failing. `load()`
    /// falls back to `.default` wholesale on a decode error, so a config.json
    /// written before a field existed would silently reset every *other*
    /// setting the user had chosen. Adding a field must stay a non-event.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config.default
        func value(_ key: CodingKeys, _ fallback: String) throws -> String {
            try c.decodeIfPresent(String.self, forKey: key) ?? fallback
        }
        baseDir = try value(.baseDir, d.baseDir)
        whisperBinary = try value(.whisperBinary, d.whisperBinary)
        whisperModel = try value(.whisperModel, d.whisperModel)
        multilingualModel = try value(.multilingualModel, d.multilingualModel)
        language = try value(.language, d.language)
        audioFormat = try value(.audioFormat, d.audioFormat)
    }

    public init(baseDir: String, whisperBinary: String, whisperModel: String,
                multilingualModel: String, language: String, audioFormat: String) {
        self.baseDir = baseDir
        self.whisperBinary = whisperBinary
        self.whisperModel = whisperModel
        self.multilingualModel = multilingualModel
        self.language = language
        self.audioFormat = audioFormat
    }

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
