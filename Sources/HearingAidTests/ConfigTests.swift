import Foundation
import HearingAidCore

func configTests() {
    suite("Config") {
        let c = Config.default
        expectEqual(c.language, "auto")
        expectEqual(c.audioFormat, "m4a")
        expect(c.whisperModel.hasSuffix("ggml-base.en.bin"), "model default")
        expectEqual(c.baseDir, "~/Recordings")

        var t = Config.default
        t.baseDir = "~/Recordings"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        expectEqual(t.expandedBaseDir.path, home + "/Recordings")

        let data = try JSONEncoder().encode(c)
        expectEqual(try JSONDecoder().decode(Config.self, from: data), c)
    }
}
