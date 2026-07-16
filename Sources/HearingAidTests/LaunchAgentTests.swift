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
}
