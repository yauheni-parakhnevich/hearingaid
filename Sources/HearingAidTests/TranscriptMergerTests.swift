import HearingAidCore

func transcriptMergerTests() {
    suite("TranscriptMerger") {
        let you = [Segment(start: 0, end: 3, text: "Hi, can you hear me?")]
        let others = [Segment(start: 5, end: 6, text: "Yes, loud and clear.")]
        let md = TranscriptMerger.merge(you: you, others: others, header: "Recording — 2026-07-15 14:30")
        let expected = """
        # Recording — 2026-07-15 14:30

        **[00:00:00] You:** Hi, can you hear me?
        **[00:00:05] Others:** Yes, loud and clear.
        """
        expectEqual(md, expected)

        let you2 = [Segment(start: 2, end: 4, text: "A"), Segment(start: 8, end: 9, text: "C")]
        let others2 = [Segment(start: 5, end: 7, text: "B")]
        let md2 = TranscriptMerger.merge(you: you2, others: others2, header: "H")
        expect(md2.contains("**[00:00:02] You:** A\n**[00:00:05] Others:** B\n**[00:00:08] You:** C"),
               "interleave by start")
    }
}
