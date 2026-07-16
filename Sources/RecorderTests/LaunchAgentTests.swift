import Foundation
import RecorderCore

func launchAgentTests() {
    suite("LaunchAgent") {
        let xml = LaunchAgent.plist(programPath: "/usr/local/bin/recorder")
        expect(xml.contains("<string>com.recorder.daemon</string>"), "label present")
        expect(xml.contains("<string>/usr/local/bin/recorder</string>"), "program path present")
        expect(xml.contains("<string>daemon</string>"), "daemon arg present")
        expect(xml.contains("<key>KeepAlive</key>"), "KeepAlive present")
        expect(xml.contains("<key>RunAtLoad</key>"), "RunAtLoad present")
        expect(LaunchAgent.plistURL.path.hasSuffix("Library/LaunchAgents/com.recorder.daemon.plist"),
               "plist URL location")
    }
}
