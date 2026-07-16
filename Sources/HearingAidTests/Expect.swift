import Foundation

// Minimal dependency-free assertion harness.
// Command Line Tools ships neither XCTest nor swift-testing, so tests are a
// plain executable target run with `swift run HearingAidTests`.

// Single-threaded test runner: the harness never runs suites concurrently,
// so unsynchronized counters are safe.
enum TestState {
    nonisolated(unsafe) static var checks = 0
    nonisolated(unsafe) static var failures = 0
}

func expect(_ condition: Bool, _ message: @autoclosure () -> String = "",
            file: StaticString = #file, line: UInt = #line) {
    TestState.checks += 1
    if !condition {
        TestState.failures += 1
        FileHandle.standardError.write(Data("FAIL [\(file):\(line)] \(message())\n".utf8))
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "",
                               file: StaticString = #file, line: UInt = #line) {
    expect(actual == expected,
           "\(message.isEmpty ? "" : message + " — ")got \(actual), expected \(expected)",
           file: file, line: line)
}

/// Runs a named suite; a thrown error is recorded as a failure rather than crashing the run.
func suite(_ name: String, _ body: () throws -> Void) {
    do { try body() } catch {
        TestState.failures += 1
        FileHandle.standardError.write(Data("FAIL [\(name)] threw: \(error)\n".utf8))
    }
}

/// Prints the summary and exits non-zero if any check failed.
func finishTests() -> Never {
    let passed = TestState.checks - TestState.failures
    print("\(passed)/\(TestState.checks) checks passed")
    exit(TestState.failures == 0 ? 0 : 1)
}
