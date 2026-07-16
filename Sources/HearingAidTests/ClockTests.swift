import HearingAidCore

func clockTests() {
    suite("Clock") {
        expectEqual(formatClock(3), "00:00:03")
        expectEqual(formatClock(65), "00:01:05")
        expectEqual(formatClock(3661), "01:01:01")
    }
}
