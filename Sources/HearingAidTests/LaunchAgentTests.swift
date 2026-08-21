import Foundation
import HearingAidCore

func launchAgentTests() {
    suite("LaunchAgent") {
        let xml = LaunchAgent.plist(programPath: "/usr/local/bin/hearingaid")
        expect(xml.contains("<string>com.hearingaid.daemon</string>"), "label present")
        expect(xml.contains("<string>/usr/local/bin/hearingaid</string>"), "program path present")
        expect(xml.contains("<string>daemon</string>"), "daemon arg present")
        expect(xml.contains("<key>KeepAlive</key>"), "KeepAlive present")
        expect(xml.contains("<key>RunAtLoad</key>"), "RunAtLoad present")
        expect(LaunchAgent.plistURL.path.hasSuffix("Library/LaunchAgents/com.hearingaid.daemon.plist"),
               "plist URL location")
    }

    // The daemon's only diagnostics are stderr lines (capture warnings, rate
    // patches). Without these keys launchd drops them and a bad recording
    // leaves no trace of why.
    suite("LaunchAgent daemon log") {
        let xml = LaunchAgent.plist(programPath: "/usr/local/bin/hearingaid")
        expect(LaunchAgent.logURL.path.hasSuffix("Library/Logs/hearingaid.log"), "log lives in ~/Library/Logs")
        expect(xml.contains("<key>StandardErrorPath</key>"), "stderr captured")
        expect(xml.contains("<key>StandardOutPath</key>"), "stdout captured")
        expect(xml.contains("<string>\(LaunchAgent.logURL.path)</string>"), "both point at the log file")
    }
}
