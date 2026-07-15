import Testing
@testable import RecorderCore

@Test func socketPathHasExpectedSuffix() {
    #expect(Paths.socketPath.hasSuffix("recorderd.sock"))
}
