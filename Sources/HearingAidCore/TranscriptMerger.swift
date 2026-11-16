public enum TranscriptMerger {
    public static func merge(you: [Segment], others: [Segment], header: String) -> String {
        var labeled: [LabeledSegment] =
            you.map { LabeledSegment(speaker: .you, segment: $0) } +
            others.map { LabeledSegment(speaker: .others, segment: $0) }
        labeled.sort { $0.segment.start < $1.segment.start }

        var lines = ["# \(header)", ""]
        for item in labeled {
            let ts = formatClock(item.segment.start)
            lines.append("**[\(ts)] \(item.speaker.rawValue):** \(item.segment.text)")
        }
        return lines.joined(separator: "\n")
    }

    /// One track with no speaker attribution — a mic-only recording hears the
    /// whole room, so a label would claim more than the audio can tell.
    public static func unlabeled(_ segments: [Segment], header: String) -> String {
        var lines = ["# \(header)", ""]
        for s in segments.sorted(by: { $0.start < $1.start }) {
            lines.append("**[\(formatClock(s.start))]** \(s.text)")
        }
        return lines.joined(separator: "\n")
    }
}
