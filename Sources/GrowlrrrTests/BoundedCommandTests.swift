import XCTest
import GrowlrrrCore

final class BoundedCommandTests: XCTestCase {

    func testReportsSuccessfulOutputAndStatus() {
        let result = BoundedCommand.run(executable: "/bin/echo", arguments: ["hello"], timeout: 2)

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "hello\n")
        XCTAssertTrue(result.stderr.isEmpty)
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.outputOverflow)
        XCTAssertTrue(result.succeeded)
    }

    func testReportsNonZeroStatusAndStderr() {
        let result = BoundedCommand.run(
            executable: "/bin/sh", arguments: ["-c", "printf err >&2; exit 3"], timeout: 2)

        XCTAssertEqual(result.status, 3)
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "err")
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.succeeded)
    }

    func testDoesNotWaitOnInheritedStdin() {
        let start = Date()
        let result = BoundedCommand.run(executable: "/bin/cat", arguments: [], timeout: 2)

        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testTimesOutAndReapsProcess() throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("growlrrr-bounded-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        let script = "echo $$ > '\(pidFile.path)'; exec sleep 10"
        let start = Date()
        let result = BoundedCommand.run(
            executable: "/bin/sh", arguments: ["-c", script], timeout: 0.3)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(elapsed, 3)

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(Int32(pidText))
        XCTAssertEqual(kill(pid, 0), -1, "timed-out child should be terminated and reaped")
    }

    func testTimesOutWhenStdoutClosesEarlyButProcessStaysAlive() {
        // A command that closes its output immediately and then keeps running
        // used to hang waitUntilExit after the read finished.
        let start = Date()
        let result = BoundedCommand.run(
            executable: "/bin/sh",
            arguments: ["-c", "exec >/dev/null; exec sleep 10"],
            timeout: 0.3)

        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testGrandchildHoldingPipeDoesNotKeepRunnerAlive() throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("growlrrr-grandchild-\(UUID().uuidString).pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
                let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: pidFile)
        }

        // The shell exits immediately, but the background sleep inherits the
        // stdout/stderr pipes and keeps them open.
        let script = "sleep 5 & echo $! > '\(pidFile.path)'; exit 0"
        let start = Date()
        let result = BoundedCommand.run(
            executable: "/bin/sh", arguments: ["-c", script], timeout: 1.0)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(result.outputOverflow)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(elapsed, 1.5)
    }

    func testStopsAndTerminatesOnExcessStdout() {
        let start = Date()
        let result = BoundedCommand.run(
            executable: "/usr/bin/yes", arguments: [], timeout: 3, stdoutLimit: 4096)

        XCTAssertTrue(result.outputOverflow)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testStopsAndTerminatesOnExcessStderr() {
        let start = Date()
        let result = BoundedCommand.run(
            executable: "/bin/sh",
            arguments: ["-c", "yes >&2"],
            timeout: 3,
            stderrLimit: 4096)

        XCTAssertTrue(result.outputOverflow)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testOutputExactlyAtLimitIsAccepted() {
        let result = BoundedCommand.run(
            executable: "/bin/sh", arguments: ["-c", "printf '12345678'"], timeout: 2, stdoutLimit: 8)

        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "12345678")
        XCTAssertFalse(result.outputOverflow)
        XCTAssertTrue(result.succeeded)
    }

    func testLaunchFailureIsReported() {
        let result = BoundedCommand.run(
            executable: "/nonexistent/definitely-not-here", arguments: [], timeout: 1)

        XCTAssertFalse(result.succeeded)
        XCTAssertNotEqual(result.status, 0)
    }

    func testNoTimeoutStillCompletesNormally() {
        let result = BoundedCommand.run(executable: "/bin/echo", arguments: ["ok"], timeout: nil)

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "ok\n")
    }
}
