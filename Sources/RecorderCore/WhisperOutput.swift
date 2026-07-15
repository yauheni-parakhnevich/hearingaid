import Foundation

public enum WhisperOutput {
    private struct Root: Decodable { let transcription: [Item] }
    private struct Item: Decodable { let offsets: Offsets; let text: String }
    private struct Offsets: Decodable { let from: Int; let to: Int }  // milliseconds

    public static func parse(_ data: Data) throws -> [Segment] {
        let root = try JSONDecoder().decode(Root.self, from: data)
        return root.transcription.compactMap { item in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return Segment(start: Double(item.offsets.from) / 1000.0,
                           end: Double(item.offsets.to) / 1000.0,
                           text: text)
        }
    }
}
