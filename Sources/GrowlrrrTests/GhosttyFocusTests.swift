import XCTest
import GrowlrrrCore

final class GhosttyFocusTests: XCTestCase {

    private let uuid = "8C1D5B6E-0F2A-4C3D-9E7F-1A2B3C4D5E6F"
    private let tty = "/dev/ttys003"

    private struct Call {
        let executable: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    private func output(_ text: String, status: Int32 = 0, timedOut: Bool = false) -> CommandResult {
        CommandResult(
            status: status, stdout: Data(text.utf8), stderr: Data(), timedOut: timedOut,
            outputOverflow: false)
    }

    private func enumerate(
        isRunning: Bool = true,
        result: CommandResult
    ) -> ([GhosttyTerminal]?, [Call]) {
        var calls: [Call] = []
        let terminals = GhosttyFocus.enumerate(
            isRunning: { isRunning },
            using: { executable, arguments, timeout in
                calls.append(Call(executable: executable, arguments: arguments, timeout: timeout))
                return result
            },
            timeout: 1.5)
        return (terminals, calls)
    }

    private func focus(
        uuid: String? = nil,
        tty: String? = nil,
        isRunning: Bool = true,
        result: CommandResult
    ) -> (Bool, [Call]) {
        var calls: [Call] = []
        let ok = GhosttyFocus.focus(
            uuid: uuid ?? self.uuid,
            tty: tty ?? self.tty,
            isRunning: { isRunning },
            using: { executable, arguments, timeout in
                calls.append(Call(executable: executable, arguments: arguments, timeout: timeout))
                return result
            },
            timeout: 1.5)
        return (ok, calls)
    }

    // MARK: - Parsing

    func testParsesValidRowsAndSkipsUnreadableOnes() {
        let valid2 = "A1B2C3D4-E5F6-4789-9ABC-DEF012345678"
        let text = """
            \(uuid)|\(tty)

            not-a-uuid|/dev/ttys002
            \(valid2)|ttys003
            missing value|/dev/ttys004
            \(valid2)|/dev/ttys005|extra
            \(valid2)|/dev/ttys006
            """

        XCTAssertEqual(
            GhosttyFocus.parseTerminals(text),
            [
                GhosttyTerminal(uuid: uuid, tty: tty),
                GhosttyTerminal(uuid: valid2, tty: "/dev/ttys006"),
            ])
    }

    func testDeduplicatesPairsAndDropsConflictingMappings() {
        let a = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
        let b = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"
        let c = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC"
        let d = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD"
        let e = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE"
        let text = [
            "\(a)|/dev/ttys001",
            "\(a)|/dev/ttys001",  // duplicate pair → one
            "\(b)|/dev/ttys002",
            "\(c)|/dev/ttys002",  // same tty, different UUIDs → both dropped
            "\(d)|/dev/ttys004",
            "\(d)|/dev/ttys005",  // same UUID, different ttys → both dropped
            "\(e)|/dev/ttys006",
        ].joined(separator: "\n")

        XCTAssertEqual(
            GhosttyFocus.parseTerminals(text),
            [
                GhosttyTerminal(uuid: a, tty: "/dev/ttys001"),
                GhosttyTerminal(uuid: e, tty: "/dev/ttys006"),
            ])
    }

    // MARK: - Enumerate

    func testEnumerateRunsFixedScriptWithTimeoutAndNoArguments() {
        let (terminals, calls) = enumerate(result: output("\(uuid)|\(tty)\n"))

        XCTAssertEqual(terminals, [GhosttyTerminal(uuid: uuid, tty: tty)])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].executable, "/usr/bin/osascript")
        XCTAssertEqual(calls[0].arguments, ["-e", GhosttyFocus.enumerateScript])
        XCTAssertGreaterThan(calls[0].timeout, 0)
        XCTAssertLessThanOrEqual(calls[0].timeout, 2)
    }

    func testEnumerateDoesNotLaunchGhosttyWhenNotRunning() {
        let (terminals, calls) = enumerate(isRunning: false, result: output("\(uuid)|\(tty)\n"))

        XCTAssertEqual(terminals, [])
        XCTAssertTrue(calls.isEmpty)
    }

    func testEnumerateReturnsNilOnScriptFailure() {
        XCTAssertNil(enumerate(result: output("", status: 1)).0)
        XCTAssertNil(enumerate(result: output("", timedOut: true)).0)
        XCTAssertNil(
            enumerate(
                result: CommandResult(
                    status: 0, stdout: Data("\(uuid)|\(tty)".utf8), stderr: Data(),
                    timedOut: false, outputOverflow: true)
            ).0)
    }

    // MARK: - Focus

    func testFocusPassesTargetOnlyThroughArguments() {
        let (ok, calls) = focus(result: output("ok|\(uuid)|\(tty)\n"))

        XCTAssertTrue(ok)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].executable, "/usr/bin/osascript")
        XCTAssertEqual(calls[0].arguments, ["-e", GhosttyFocus.focusScript, "--", uuid, tty])
        XCTAssertGreaterThan(calls[0].timeout, 0)
        XCTAssertLessThanOrEqual(calls[0].timeout, 2)
        XCTAssertFalse(GhosttyFocus.focusScript.contains(uuid))
        XCTAssertFalse(GhosttyFocus.focusScript.contains(tty))
    }

    func testFocusRejectsMalformedTargetsWithoutRunningScript() {
        XCTAssertFalse(focus(uuid: "not-a-uuid", result: output("ok|\(uuid)|\(tty)")).0)
        XCTAssertFalse(focus(tty: "ttys003", result: output("ok|\(uuid)|\(tty)")).0)
        XCTAssertFalse(focus(tty: "/dev/ttys003\n", result: output("ok|\(uuid)|\(tty)")).0)
        let (ok, calls) = focus(uuid: "not-a-uuid", result: output("ok|\(uuid)|\(tty)"))
        XCTAssertFalse(ok)
        XCTAssertTrue(calls.isEmpty)
    }

    func testFocusFailsWithoutRunningScriptWhenGhosttyNotRunning() {
        let (ok, calls) = focus(isRunning: false, result: output("ok|\(uuid)|\(tty)"))

        XCTAssertFalse(ok)
        XCTAssertTrue(calls.isEmpty)
    }

    func testFocusRequiresExactAcknowledgedUUIDAndTTY() {
        let wrongUUID = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
        let wrongTTY = "/dev/ttys099"
        let failures: [CommandResult] = [
            output("error:matches=0\n"),
            output("ok|\(wrongUUID)|\(tty)\n"),
            output("ok|\(uuid)|\(wrongTTY)\n"),
            output("garbage\n"),
            output("ok|\(uuid)|\(tty)\n", status: 1),
            output("ok|\(uuid)|\(tty)\n", timedOut: true),
        ]
        for result in failures {
            let (ok, calls) = focus(result: result)
            XCTAssertFalse(ok, String(decoding: result.stdout, as: UTF8.self))
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testScriptsCarryTheRequiredContract() {
        XCTAssertTrue(GhosttyFocus.enumerateScript.contains("terminals"))
        XCTAssertTrue(GhosttyFocus.enumerateScript.contains("tty"))
        XCTAssertFalse(GhosttyFocus.enumerateScript.localizedCaseInsensitiveContains("focus"))
        XCTAssertTrue(GhosttyFocus.focusScript.contains("on run argv"))
        XCTAssertTrue(GhosttyFocus.focusScript.contains("item 1 of argv"))
        XCTAssertTrue(GhosttyFocus.focusScript.contains("item 2 of argv"))
        XCTAssertTrue(GhosttyFocus.focusScript.contains("terminal id"))
        XCTAssertTrue(GhosttyFocus.focusScript.contains("focus"))
    }
}
