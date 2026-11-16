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

    suite("TranscriptMerger.unlabeled") {
        // Out of order on purpose: output must be sorted by start.
        let room = [Segment(start: 6, end: 8, text: "let's start with the budget"),
                    Segment(start: 3, end: 5, text: "morning everyone")]
        let md = TranscriptMerger.unlabeled(room, header: "Recording — 2026-11-16 10:00")
        let expected = """
        # Recording — 2026-11-16 10:00

        **[00:00:03]** morning everyone
        **[00:00:06]** let's start with the budget
        """
        expectEqual(md, expected)

        expectEqual(TranscriptMerger.unlabeled([], header: "H"), "# H\n",
                    "no segments leaves just the header block")
    }
}
