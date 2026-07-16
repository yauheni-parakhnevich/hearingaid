public struct Segment: Equatable, Sendable {
    public let start: Double   // seconds
    public let end: Double
    public let text: String
    public init(start: Double, end: Double, text: String) {
        self.start = start; self.end = end; self.text = text
    }
}

public enum Speaker: String, Sendable {
    case you = "You"
    case others = "Others"
}

public struct LabeledSegment: Equatable, Sendable {
    public let speaker: Speaker
    public let segment: Segment
    public init(speaker: Speaker, segment: Segment) {
        self.speaker = speaker; self.segment = segment
    }
}
