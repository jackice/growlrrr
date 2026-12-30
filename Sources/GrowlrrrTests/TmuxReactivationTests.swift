import XCTest
import GrowlrrrCore

private enum Fx {
    static let uuid1 = "8C1D5B6E-0F2A-4C3D-9E7F-1A2B3C4D5E6F"
    static let uuid2 = "11111111-2222-4333-8444-555555555555"
    static let tty1 = "/dev/ttys003"
    static let tty2 = "/dev/ttys004"
}

private final class Harness {
    struct Call {
        let executable: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    enum FixtureError: Error {
        case socket(String)
    }

    let tempDir: URL
    let tmuxPath: String
    let socketPath: String
    let socketFD: Int32
    var origin: TmuxOrigin

    var paneResponses: [CommandResult]
    var clientResponses: [CommandResult]
    var postCheckResponses: [CommandResult]
    var switchResponse: CommandResult
    var enumerateResponses: [CommandResult]
    var focusResponse: CommandResult
    var runningResponses: [Bool]

    private(set) var tmuxCalls: [Call] = []
    private(set) var osascriptCalls: [Call] = []
    private var paneIndex = 0
    private var clientIndex = 0
    private var postCheckIndex = 0
    private var enumerateIndex = 0
    private var runningIndex = 0

    // MARK: Fixtures

    static func paneLine(
        session: String = "$0",
        window: String = "@1",
        pane: String = "%12",
        serverPid: Int = 1234,
        start: Int = 100,
        uid: Int? = nil,
        panePid: Int = 2222,
        dead: Int = 0,
        tty: String = "/dev/ttys015"
    ) -> String {
        [
            String(serverPid), String(start), String(uid ?? Int(getuid())), session, window, pane,
            String(panePid), String(dead), tty,
        ].joined(separator: "|")
    }

    static func clientLine(
        tty: String = Fx.tty1,
        pid: Int = 34567,
        created: Int = 500,
        session: String = "$0",
        control: Int = 0,
        readonly: Int = 0
    ) -> String {
        [tty, String(pid), String(created), session, String(control), String(readonly)]
            .joined(separator: "|")
    }

    static func postCheckLine(
        tty: String = Fx.tty1,
        pid: Int = 34567,
        created: Int = 500,
        session: String = "$0",
        window: String = "@1",
        pane: String = "%12",
        control: Int = 0,
        readonly: Int = 0
    ) -> String {
        [
            tty, String(pid), String(created), session, window, pane, String(control),
            String(readonly),
        ].joined(separator: "|")
    }

    static func ok(_ text: String) -> CommandResult {
        CommandResult(
            status: 0, stdout: Data(text.utf8), stderr: Data(), timedOut: false,
            outputOverflow: false)
    }

    static func okData(_ data: Data) -> CommandResult {
        CommandResult(
            status: 0, stdout: data, stderr: Data(), timedOut: false, outputOverflow: false)
    }

    static func failed(status: Int32 = 1, stderr: String = "") -> CommandResult {
        CommandResult(
            status: status, stdout: Data(), stderr: Data(stderr.utf8), timedOut: false,
            outputOverflow: false)
    }

    static func timedOut() -> CommandResult {
        CommandResult(
            status: -1, stdout: Data(), stderr: Data(), timedOut: true, outputOverflow: false)
    }

    // MARK: Setup

    init() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("growlrrr-reactivation-\(UUID().uuidString)")
        let binDir = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let tmuxURL = binDir.appendingPathComponent("tmux")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tmuxURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: tmuxURL.path)
        tmuxPath = tmuxURL.path

        let path = "/tmp/grrr-react-\(UUID().uuidString.prefix(8))"
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FixtureError.socket(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8CString)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { buffer in
                for (index, byte) in bytes.enumerated() {
                    buffer[index] = byte
                }
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                Darwin.bind(fd, addr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            throw FixtureError.socket(path)
        }
        socketFD = fd
        socketPath = path

        paneResponses = [Harness.ok(Harness.paneLine() + "\n")]
        clientResponses = [Harness.ok(Harness.clientLine() + "\n")]
        postCheckResponses = [Harness.ok(Harness.postCheckLine() + "\n")]
        switchResponse = Harness.ok("")
        enumerateResponses = [Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n")]
        focusResponse = Harness.ok("ok|\(Fx.uuid1)|\(Fx.tty1)\n")
        runningResponses = [true]

        origin = TmuxOrigin(
            tmuxExecutable: tmuxURL.path,
            socketPath: path,
            serverPid: 1234,
            serverStartTime: 100,
            serverUid: Int(getuid()),
            paneId: "%12",
            panePid: 2222,
            preferredSessionId: "$0",
            capturedWindowId: "@1",
            ghosttyHint: true,
            preferredClient: TmuxPreferredClient(
                tty: Fx.tty1, pid: 34567, created: 500))
    }

    func makeOrigin(
        preferredSessionId: String? = "$0",
        ghosttyHint: Bool = true,
        preferredClient: TmuxPreferredClient? = TmuxPreferredClient(
            tty: Fx.tty1, pid: 34567, created: 500),
        serverPid: Int = 1234,
        serverStartTime: Int = 100,
        paneId: String = "%12",
        panePid: Int = 2222,
        tmuxExecutable: String? = nil,
        socketPath: String? = nil
    ) -> TmuxOrigin {
        TmuxOrigin(
            tmuxExecutable: tmuxExecutable ?? tmuxPath,
            socketPath: socketPath ?? self.socketPath,
            serverPid: serverPid,
            serverStartTime: serverStartTime,
            serverUid: Int(getuid()),
            paneId: paneId,
            panePid: panePid,
            preferredSessionId: preferredSessionId,
            capturedWindowId: "@1",
            ghosttyHint: ghosttyHint,
            preferredClient: preferredClient)
    }

    func cleanup() {
        close(socketFD)
        unlink(socketPath)
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Running

    private func next(_ responses: [CommandResult], _ index: inout Int) -> CommandResult {
        let result = responses[min(index, responses.count - 1)]
        index += 1
        return result
    }

    private func nextRunning() -> Bool {
        let value = runningResponses[min(runningIndex, runningResponses.count - 1)]
        runningIndex += 1
        return value
    }

    private func handleTmux(
        _ executable: String, _ arguments: [String], _ timeout: TimeInterval
    ) -> CommandResult {
        tmuxCalls.append(Call(executable: executable, arguments: arguments, timeout: timeout))
        if arguments.contains("list-panes") {
            return next(paneResponses, &paneIndex)
        }
        if arguments.contains("switch-client") {
            return switchResponse
        }
        if arguments.contains("list-clients") {
            if arguments.contains(where: { $0.contains("#{window_id}") }) {
                return next(postCheckResponses, &postCheckIndex)
            }
            return next(clientResponses, &clientIndex)
        }
        return Harness.failed(status: 64)
    }

    private func handleGhostty(
        _ executable: String, _ arguments: [String], _ timeout: TimeInterval
    ) -> CommandResult {
        osascriptCalls.append(Call(executable: executable, arguments: arguments, timeout: timeout))
        guard arguments.count >= 2, arguments[0] == "-e" else {
            return Harness.failed(status: 64)
        }
        if arguments[1] == GhosttyFocus.enumerateScript {
            return next(enumerateResponses, &enumerateIndex)
        }
        if arguments[1] == GhosttyFocus.focusScript {
            return focusResponse
        }
        return Harness.failed(status: 64)
    }

    func run(budget: TimeInterval = 5.0) -> TmuxReactivationOutcome {
        TmuxReactivation.run(
            origin: origin,
            tmuxRunner: { executable, arguments, timeout in
                self.handleTmux(executable, arguments, timeout)
            },
            ghosttyIsRunning: { self.nextRunning() },
            ghosttyRunner: { executable, arguments, timeout in
                self.handleGhostty(executable, arguments, timeout)
            },
            totalBudget: budget)
    }

    func entryRun(
        arguments: [String],
        budget: TimeInterval = 5.0,
        stderr: @escaping (String) -> Void
    ) -> Int32 {
        TmuxReactivateEntry.run(
            arguments: arguments,
            tmuxRunner: { executable, arguments, timeout in
                self.handleTmux(executable, arguments, timeout)
            },
            ghosttyIsRunning: { self.nextRunning() },
            ghosttyRunner: { executable, arguments, timeout in
                self.handleGhostty(executable, arguments, timeout)
            },
            totalBudget: budget,
            errorOutput: stderr)
    }

    // MARK: Call views

    var switchCalls: [Call] { tmuxCalls.filter { $0.arguments.contains("switch-client") } }
    var switchCall: Call? { switchCalls.first }
    var listPanesCalls: [Call] { tmuxCalls.filter { $0.arguments.contains("list-panes") } }
    var listClientsCalls: [Call] {
        tmuxCalls.filter {
            $0.arguments.contains("list-clients")
                && !$0.arguments.contains(where: { $0.contains("#{window_id}") })
        }
    }
    var postCheckCalls: [Call] {
        tmuxCalls.filter {
            $0.arguments.contains("list-clients")
                && $0.arguments.contains(where: { $0.contains("#{window_id}") })
        }
    }
    var enumerateCalls: [Call] {
        osascriptCalls.filter {
            $0.arguments.count > 1 && $0.arguments[1] == GhosttyFocus.enumerateScript
        }
    }
    var focusCalls: [Call] {
        osascriptCalls.filter {
            $0.arguments.count > 1 && $0.arguments[1] == GhosttyFocus.focusScript
        }
    }

    func tmuxKinds() -> [String] {
        tmuxCalls.map { call in
            if call.arguments.contains("list-panes") { return "panes" }
            if call.arguments.contains("switch-client") { return "switch" }
            if call.arguments.contains("list-clients") {
                if call.arguments.contains(where: { $0.contains("#{window_id}") }) {
                    return "postcheck"
                }
                return "clients"
            }
            return "other"
        }
    }
}

final class TmuxReactivationTests: XCTestCase {

    private func makeHarness() throws -> Harness {
        let harness = try Harness()
        addTeardownBlock { harness.cleanup() }
        return harness
    }

    private func term(_ uuid: String, _ tty: String) -> GhosttyTerminal {
        GhosttyTerminal(uuid: uuid, tty: tty)
    }

    private func client(
        _ tty: String,
        pid: Int = 34567,
        created: Int = 500,
        session: String = "$0",
        control: Bool = false,
        readonly: Bool = false
    ) -> TmuxClientRecord {
        TmuxClientRecord(
            tty: tty, pid: pid, created: created, sessionId: session, controlMode: control,
            readonly: readonly)
    }

    // MARK: - Exact flow

    func testExactFlowSwitchesAndFocusesTheSelectedViewer() throws {
        let h = try makeHarness()

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .exact)
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertEqual(outcome.diagnostic, "exact")
        XCTAssertEqual(h.tmuxKinds(), ["panes", "clients", "panes", "clients", "switch", "postcheck"])
        XCTAssertEqual(h.enumerateCalls.count, 2)
        XCTAssertEqual(h.focusCalls.count, 1)

        let switchCall = try XCTUnwrap(h.switchCall)
        XCTAssertEqual(switchCall.executable, h.tmuxPath)
        XCTAssertEqual(
            switchCall.arguments,
            ["-N", "-S", h.socketPath, "switch-client", "-E", "-c", Fx.tty1, "-t", "$0:@1.%12"])

        let focusCall = try XCTUnwrap(h.focusCalls.first)
        XCTAssertEqual(focusCall.executable, "/usr/bin/osascript")
        XCTAssertEqual(
            focusCall.arguments, ["-e", GhosttyFocus.focusScript, "--", Fx.uuid1, Fx.tty1])

        for call in h.tmuxCalls {
            XCTAssertGreaterThan(call.timeout, 0)
            XCTAssertLessThanOrEqual(call.timeout, 1.0)
        }
        for call in h.osascriptCalls {
            XCTAssertGreaterThan(call.timeout, 0)
            XCTAssertLessThanOrEqual(call.timeout, 1.5)
        }
        XCTAssertLessThanOrEqual(h.enumerateCalls[0].timeout, 1.5)
    }

    func testSelectsSingleViewerFromOtherSessionAndSwitchesToTarget() throws {
        let h = try makeHarness()
        h.origin = h.makeOrigin(preferredSessionId: "$0", preferredClient: nil)
        h.clientResponses = [Harness.ok(Harness.clientLine(session: "$7") + "\n")]
        h.postCheckResponses = [Harness.ok(Harness.postCheckLine(session: "$0") + "\n")]

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .exact)
        XCTAssertEqual(
            try XCTUnwrap(h.switchCall).arguments,
            ["-N", "-S", h.socketPath, "switch-client", "-E", "-c", Fx.tty1, "-t", "$0:@1.%12"])
    }

    func testPrefersViewerAlreadyOnTargetSessionOverOtherSessions() throws {
        let h = try makeHarness()
        h.clientResponses = [
            Harness.ok(
                Harness.clientLine(tty: Fx.tty1, pid: 34567, created: 500, session: "$7") + "\n"
                    + Harness.clientLine(tty: Fx.tty2, pid: 34568, created: 501, session: "$0")
                    + "\n")
        ]
        h.enumerateResponses = [
            Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid2)|\(Fx.tty2)\n")
        ]
        h.postCheckResponses = [
            Harness.ok(
                Harness.postCheckLine(
                    tty: Fx.tty2, pid: 34568, created: 501, session: "$0") + "\n")
        ]
        h.focusResponse = Harness.ok("ok|\(Fx.uuid2)|\(Fx.tty2)\n")

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .exact)
        XCTAssertEqual(
            try XCTUnwrap(h.switchCall).arguments,
            ["-N", "-S", h.socketPath, "switch-client", "-E", "-c", Fx.tty2, "-t", "$0:@1.%12"])
        XCTAssertEqual(try XCTUnwrap(h.focusCalls.first).arguments.last, Fx.tty2)
        XCTAssertTrue(
            try XCTUnwrap(h.focusCalls.first).arguments.contains(Fx.uuid2))
    }

    func testUsesPreferredClientToBreakTieAmongViewersOnTargetSession() throws {
        let h = try makeHarness()
        h.origin = h.makeOrigin(
            preferredClient: TmuxPreferredClient(tty: Fx.tty2, pid: 34568, created: 501))
        h.clientResponses = [
            Harness.ok(
                Harness.clientLine(tty: Fx.tty1, pid: 34567, created: 500, session: "$0") + "\n"
                    + Harness.clientLine(tty: Fx.tty2, pid: 34568, created: 501, session: "$0")
                    + "\n")
        ]
        h.enumerateResponses = [
            Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid2)|\(Fx.tty2)\n")
        ]
        h.postCheckResponses = [
            Harness.ok(
                Harness.postCheckLine(
                    tty: Fx.tty2, pid: 34568, created: 501, session: "$0") + "\n")
        ]
        h.focusResponse = Harness.ok("ok|\(Fx.uuid2)|\(Fx.tty2)\n")

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .exact)
        XCTAssertEqual(
            try XCTUnwrap(h.switchCall).arguments,
            ["-N", "-S", h.socketPath, "switch-client", "-E", "-c", Fx.tty2, "-t", "$0:@1.%12"])
    }

    func testPreferredClientTieBreakRequiresExactTTYPidAndCreated() throws {
        for preferred in [
            TmuxPreferredClient(tty: Fx.tty1, pid: 99999, created: 500),
            TmuxPreferredClient(tty: Fx.tty1, pid: 34567, created: 499),
        ] {
            let h = try makeHarness()
            h.origin = h.makeOrigin(preferredClient: preferred)
            h.clientResponses = [
                Harness.ok(
                    Harness.clientLine(tty: Fx.tty1, pid: 34567, created: 500, session: "$0") + "\n"
                        + Harness.clientLine(tty: Fx.tty2, pid: 34568, created: 501, session: "$0")
                        + "\n")
            ]
            h.enumerateResponses = [
                Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid2)|\(Fx.tty2)\n")
            ]

            let outcome = h.run()

            XCTAssertEqual(outcome.result, .unavailable(.ambiguousViewer))
            XCTAssertEqual(outcome.exitCode, 10)
            XCTAssertTrue(h.switchCalls.isEmpty)
            XCTAssertTrue(h.focusCalls.isEmpty)
            XCTAssertEqual(h.listPanesCalls.count, 1)
            XCTAssertEqual(h.listClientsCalls.count, 1)
            XCTAssertEqual(h.enumerateCalls.count, 1)
        }
    }

    func testAmbiguousViewersWithoutHintStillProvideViewerEvidence() throws {
        let h = try makeHarness()
        h.origin = h.makeOrigin(ghosttyHint: false, preferredClient: nil)
        h.clientResponses = [
            Harness.ok(
                Harness.clientLine(tty: Fx.tty1, pid: 34567, created: 500, session: "$0") + "\n"
                    + Harness.clientLine(tty: Fx.tty2, pid: 34568, created: 501, session: "$0")
                    + "\n")
        ]
        h.enumerateResponses = [
            Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid2)|\(Fx.tty2)\n")
        ]

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .unavailable(.ambiguousViewer))
        XCTAssertEqual(outcome.exitCode, 10)
        XCTAssertTrue(h.switchCalls.isEmpty)
        XCTAssertTrue(h.focusCalls.isEmpty)
        XCTAssertEqual(h.postCheckCalls.count, 0)
    }

    // MARK: - No viewer and evidence

    func testNoViewerExitCodeDependsOnGhosttyEvidence() throws {
        // Ghostty client exists, but no Ghostty terminal has that TTY.
        for (hint, expectedExit) in [(true, Int32(10)), (false, Int32(11))] {
            let h = try makeHarness()
            h.origin = h.makeOrigin(ghosttyHint: hint, preferredClient: nil)
            h.enumerateResponses = [Harness.ok("")]

            let outcome = h.run()

            XCTAssertEqual(outcome.result, .unavailable(.noViewer))
            XCTAssertEqual(outcome.exitCode, expectedExit)
            XCTAssertTrue(h.switchCalls.isEmpty)
            XCTAssertTrue(h.focusCalls.isEmpty)
            XCTAssertEqual(h.postCheckCalls.count, 0)
        }
    }

    func testNoClientsOrGhosttyNotRunningProducesNoViewer() throws {
        let noClients = try makeHarness()
        noClients.clientResponses = [Harness.ok("")]
        XCTAssertEqual(noClients.run().result, .unavailable(.noViewer))
        XCTAssertTrue(noClients.enumerateCalls.isEmpty)

        let notRunning = try makeHarness()
        notRunning.runningResponses = [false]
        let outcome = notRunning.run()
        XCTAssertEqual(outcome.result, .unavailable(.noViewer))
        XCTAssertEqual(outcome.exitCode, 10)
        XCTAssertTrue(notRunning.enumerateCalls.isEmpty)
        XCTAssertTrue(notRunning.switchCalls.isEmpty)
    }

    func testUnrelatedDeadPaneWithEmptyPIDDoesNotBreakReactivation() throws {
        let h = try makeHarness()
        let dead = "1234|100|\(Int(getuid()))|$0|@0|%99||1|/dev/ttys094"
        h.paneResponses = [Harness.ok(Harness.paneLine() + "\n" + dead + "\n")]

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .exact)
        XCTAssertEqual(
            try XCTUnwrap(h.switchCall).arguments.last, "$0:@1.%12")
    }

    func testControlClientWithoutTTYDoesNotBreakClickOrPostCheck() throws {
        let h = try makeHarness()
        h.clientResponses = [
            Harness.ok("|91000|1798595818|$0|1|0\n" + Harness.clientLine() + "\n")
        ]
        h.postCheckResponses = [
            Harness.ok("|91000|1798595818|$0|@0|%0|1|0\n" + Harness.postCheckLine() + "\n")
        ]

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .exact)
        XCTAssertEqual(h.focusCalls.count, 1)
    }

    func testConflictingTerminalMappingsAreNotUsable() throws {
        // Same TTY mapped to two UUIDs → TTY unusable.
        let sameTTY = try makeHarness()
        sameTTY.enumerateResponses = [Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid2)|\(Fx.tty1)\n")]
        XCTAssertEqual(sameTTY.run().result, .unavailable(.noViewer))

        // Same UUID mapped to two TTys → UUID unusable.
        let sameUUID = try makeHarness()
        sameUUID.enumerateResponses = [
            Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid1)|\(Fx.tty2)\n")
        ]
        XCTAssertEqual(sameUUID.run().result, .unavailable(.noViewer))

        // Duplicate identical pair is just one viewer.
        let duplicate = try makeHarness()
        duplicate.enumerateResponses = [
            Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid1)|\(Fx.tty1)\n")
        ]
        XCTAssertEqual(duplicate.run().result, .exact)
    }

    // MARK: - Target identity and links

    func testServerAndPaneIdentityChangesRejectBeforeMutation() throws {
        let cases: [(String, Harness, TmuxReactivationReason)] = [
            ("server pid", try makeHarness(), .serverChanged),
            ("start time", try makeHarness(), .serverChanged),
            ("uid", try makeHarness(), .serverChanged),
            ("pane gone", try makeHarness(), .paneGone),
            ("dead pane", try makeHarness(), .paneChanged),
            ("pane pid", try makeHarness(), .paneChanged),
            ("bad pane tty", try makeHarness(), .paneChanged),
            ("window conflict", try makeHarness(), .paneChanged),
            ("malformed", try makeHarness(), .queryFailed),
            ("timeout", try makeHarness(), .timeout),
            ("failed", try makeHarness(), .queryFailed),
        ]
        func configure(_ harness: Harness, _ name: String) {
            let config: () -> [CommandResult] = {
                switch name {
                case "server pid":
                    return [Harness.ok(Harness.paneLine(serverPid: 999) + "\n")]
                case "start time":
                    return [Harness.ok(Harness.paneLine(start: 101) + "\n")]
                case "uid":
                    return [Harness.ok(Harness.paneLine(uid: Int(getuid()) + 1) + "\n")]
                case "pane gone":
                    return [Harness.ok(Harness.paneLine(pane: "%99") + "\n")]
                case "dead pane":
                    return [Harness.ok(Harness.paneLine(dead: 1) + "\n")]
                case "pane pid":
                    return [Harness.ok(Harness.paneLine(panePid: 2223) + "\n")]
                case "bad pane tty":
                    return [Harness.ok(Harness.paneLine(tty: "") + "\n")]
                case "window conflict":
                    return [
                        Harness.ok(
                            Harness.paneLine(window: "@1") + "\n" + Harness.paneLine(window: "@2")
                                + "\n")
                    ]
                case "malformed":
                    return [Harness.ok("bad\n")]
                case "timeout":
                    return [Harness.timedOut()]
                case "failed":
                    return [Harness.failed(status: 1)]
                default:
                    return []
                }
            }
            harness.paneResponses = config()
        }
        for (name, harness, reason) in cases {
            configure(harness, name)
            harness.origin = harness.makeOrigin(ghosttyHint: false)
            let outcome = harness.run()
            XCTAssertEqual(outcome.result, .unavailable(reason), name)
            XCTAssertEqual(outcome.exitCode, 11, name)
            XCTAssertTrue(harness.switchCalls.isEmpty, name)
            XCTAssertTrue(harness.focusCalls.isEmpty, name)
            XCTAssertTrue(harness.enumerateCalls.isEmpty, name)
            XCTAssertEqual(harness.listClientsCalls.count, 0, name)
        }
    }

    func testClientQueryFailuresRejectBeforeEnumerationOrMutation() throws {
        let timedOut = try makeHarness()
        timedOut.clientResponses = [Harness.timedOut()]
        let a = timedOut.run()
        XCTAssertEqual(a.result, .unavailable(.timeout))
        XCTAssertTrue(timedOut.switchCalls.isEmpty)
        XCTAssertTrue(timedOut.enumerateCalls.isEmpty)

        let failed = try makeHarness()
        failed.clientResponses = [Harness.failed(status: 1)]
        XCTAssertEqual(failed.run().result, .unavailable(.queryFailed))
        XCTAssertTrue(failed.switchCalls.isEmpty)

        let malformed = try makeHarness()
        malformed.clientResponses = [Harness.ok("garbage\n")]
        XCTAssertEqual(malformed.run().result, .unavailable(.queryFailed))
        XCTAssertTrue(malformed.switchCalls.isEmpty)
    }

    func testAmbiguousLinkedSessionsRejectWithoutValidHint() throws {
        let noHint = try makeHarness()
        noHint.origin = noHint.makeOrigin(preferredSessionId: nil, preferredClient: nil)
        noHint.paneResponses = [
            Harness.ok(
                Harness.paneLine(session: "$0", window: "@1") + "\n"
                    + Harness.paneLine(session: "$1", window: "@1") + "\n")
        ]
        let outcome = noHint.run()
        XCTAssertEqual(outcome.result, .unavailable(.ambiguousSession))
        XCTAssertTrue(noHint.switchCalls.isEmpty)
        XCTAssertTrue(noHint.listClientsCalls.isEmpty)

        let staleHint = try makeHarness()
        staleHint.origin = staleHint.makeOrigin(preferredSessionId: "$9", preferredClient: nil)
        staleHint.paneResponses = [
            Harness.ok(
                Harness.paneLine(session: "$0", window: "@1") + "\n"
                    + Harness.paneLine(session: "$1", window: "@1") + "\n")
        ]
        XCTAssertEqual(staleHint.run().result, .unavailable(.ambiguousSession))
        XCTAssertTrue(staleHint.switchCalls.isEmpty)
    }

    func testUsesValidSessionHintOrSingleRemainingLink() throws {
        // Valid hint selects that linked session, even when the client is elsewhere.
        let hinted = try makeHarness()
        hinted.origin = hinted.makeOrigin(preferredSessionId: "$1", preferredClient: nil)
        hinted.paneResponses = [
            Harness.ok(
                Harness.paneLine(session: "$0", window: "@1") + "\n"
                    + Harness.paneLine(session: "$1", window: "@1") + "\n")
        ]
        hinted.postCheckResponses = [Harness.ok(Harness.postCheckLine(session: "$1") + "\n")]
        let hintedOutcome = hinted.run()
        XCTAssertEqual(hintedOutcome.result, .exact)
        XCTAssertEqual(
            try XCTUnwrap(hinted.switchCall).arguments.last, "$1:@1.%12")

        // Stale hint with a single link follows the pane's new position.
        let moved = try makeHarness()
        moved.origin = moved.makeOrigin(preferredSessionId: "$9", preferredClient: nil)
        moved.paneResponses = [Harness.ok(Harness.paneLine(session: "$3", window: "@7") + "\n")]
        moved.postCheckResponses = [
            Harness.ok(Harness.postCheckLine(session: "$3", window: "@7") + "\n")
        ]
        let movedOutcome = moved.run()
        XCTAssertEqual(movedOutcome.result, .exact)
        XCTAssertEqual(try XCTUnwrap(moved.switchCall).arguments.last, "$3:@7.%12")
    }

    // MARK: - Pre-mutation re-verification

    func testReverifyFailuresStopBeforeSwitch() throws {
        // Reverify panes failures.
        let reverifyPanes: [(String, [CommandResult], TmuxReactivationReason)] = [
            ("timeout", [Harness.ok(Harness.paneLine() + "\n"), Harness.timedOut()], .timeout),
            (
                "server changed",
                [Harness.ok(Harness.paneLine() + "\n"), Harness.ok(Harness.paneLine(serverPid: 999) + "\n")],
                .serverChanged
            ),
            (
                "pane moved to another link",
                [
                    Harness.ok(Harness.paneLine() + "\n"),
                    Harness.ok(Harness.paneLine(session: "$1") + "\n"),
                ],
                .changedDuringCheck
            ),
        ]
        for (name, responses, reason) in reverifyPanes {
            let h = try makeHarness()
            h.origin = h.makeOrigin(ghosttyHint: false)
            h.paneResponses = responses
            let outcome = h.run()
            XCTAssertEqual(outcome.result, .unavailable(reason), name)
            XCTAssertEqual(outcome.exitCode, 10, name)  // viewer was found before reverify
            XCTAssertTrue(h.switchCalls.isEmpty, name)
            XCTAssertTrue(h.focusCalls.isEmpty, name)
            XCTAssertEqual(h.postCheckCalls.count, 0, name)
        }

        // Reverify clients failures.
        let reverifyClients: [(String, [CommandResult], TmuxReactivationReason)] = [
            (
                "client gone",
                [Harness.ok(Harness.clientLine() + "\n"), Harness.ok("")],
                .changedDuringCheck
            ),
            (
                "client moved session",
                [
                    Harness.ok(Harness.clientLine() + "\n"),
                    Harness.ok(Harness.clientLine(session: "$1") + "\n"),
                ],
                .changedDuringCheck
            ),
            (
                "reconnected same tty",
                [
                    Harness.ok(Harness.clientLine() + "\n"),
                    Harness.ok(Harness.clientLine(pid: 99999, created: 600) + "\n"),
                ],
                .changedDuringCheck
            ),
            ("query failed", [Harness.ok(Harness.clientLine() + "\n"), Harness.failed()], .queryFailed),
            ("timeout", [Harness.ok(Harness.clientLine() + "\n"), Harness.timedOut()], .timeout),
        ]
        for (name, responses, reason) in reverifyClients {
            let h = try makeHarness()
            h.origin = h.makeOrigin(ghosttyHint: false)
            h.clientResponses = responses
            let outcome = h.run()
            XCTAssertEqual(outcome.result, .unavailable(reason), name)
            XCTAssertEqual(outcome.exitCode, 10, name)
            XCTAssertTrue(h.switchCalls.isEmpty, name)
            XCTAssertTrue(h.focusCalls.isEmpty, name)
        }

        // Reverify terminal mapping failures.
        let reverifyTerminals: [(String, [CommandResult], TmuxReactivationReason)] = [
            (
                "uuid now has another tty",
                [
                    Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n"),
                    Harness.ok("\(Fx.uuid1)|\(Fx.tty2)\n"),
                ],
                .changedDuringCheck
            ),
            (
                "tty now has another uuid",
                [
                    Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n"),
                    Harness.ok("\(Fx.uuid2)|\(Fx.tty1)\n"),
                ],
                .changedDuringCheck
            ),
            (
                "script failed",
                [Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n"), Harness.failed()],
                .scriptUnavailable
            ),
            (
                "script timed out",
                [Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n"), Harness.timedOut()],
                .scriptUnavailable
            ),
        ]
        for (name, responses, reason) in reverifyTerminals {
            let h = try makeHarness()
            h.origin = h.makeOrigin(ghosttyHint: false)
            h.enumerateResponses = responses
            let outcome = h.run()
            XCTAssertEqual(outcome.result, .unavailable(reason), name)
            XCTAssertEqual(outcome.exitCode, 10, name)
            XCTAssertTrue(h.switchCalls.isEmpty, name)
            XCTAssertTrue(h.focusCalls.isEmpty, name)
        }
    }

    // MARK: - Switch, post-check, focus failures

    func testSwitchFailureIsPartialAndSkipsPostCheckAndFocus() throws {
        for response in [Harness.failed(status: 1), Harness.timedOut()] {
            let h = try makeHarness()
            h.switchResponse = response
            let outcome = h.run()
            XCTAssertEqual(outcome.result, .partial(.switchFailed))
            XCTAssertEqual(outcome.exitCode, 10)
            XCTAssertEqual(h.switchCalls.count, 1)
            XCTAssertEqual(h.postCheckCalls.count, 0)
            XCTAssertTrue(h.focusCalls.isEmpty)
        }
    }

    func testPostCheckFailuresArePartialAndSkipFocus() throws {
        let responses: [(String, CommandResult)] = [
            ("wrong session", Harness.ok(Harness.postCheckLine(session: "$1") + "\n")),
            ("wrong window", Harness.ok(Harness.postCheckLine(window: "@2") + "\n")),
            ("wrong pane", Harness.ok(Harness.postCheckLine(pane: "%99") + "\n")),
            ("wrong pid", Harness.ok(Harness.postCheckLine(pid: 99999) + "\n")),
            ("wrong created", Harness.ok(Harness.postCheckLine(created: 999) + "\n")),
            ("missing", Harness.ok("")),
            ("failed", Harness.failed(status: 1)),
            ("timeout", Harness.timedOut()),
            ("malformed", Harness.ok("garbage\n")),
        ]
        for (name, response) in responses {
            let h = try makeHarness()
            h.postCheckResponses = [response]
            let outcome = h.run()
            XCTAssertEqual(outcome.result, .partial(.postCheckFailed), name)
            XCTAssertEqual(outcome.exitCode, 10, name)
            XCTAssertEqual(h.switchCalls.count, 1, name)
            XCTAssertTrue(h.focusCalls.isEmpty, name)
        }
    }

    func testFocusFailureIsPartialAndDoesNotSwitchAgain() throws {
        for response in [
            Harness.failed(status: 1),
            Harness.timedOut(),
            Harness.ok("error:matches=0\n"),
            Harness.ok("ok|\(Fx.uuid2)|\(Fx.tty1)\n"),
        ] {
            let h = try makeHarness()
            h.focusResponse = response
            let outcome = h.run()
            XCTAssertEqual(outcome.result, .partial(.focusFailed))
            XCTAssertEqual(outcome.exitCode, 10)
            XCTAssertEqual(h.switchCalls.count, 1)
            XCTAssertEqual(h.focusCalls.count, 1)
        }
    }

    func testGhosttyQuittingBeforeFocusIsPartialWithoutRunningScript() throws {
        let h = try makeHarness()
        h.runningResponses = [true, true, false]

        let outcome = h.run()

        XCTAssertEqual(outcome.result, .partial(.focusFailed))
        XCTAssertEqual(outcome.exitCode, 10)
        XCTAssertEqual(h.switchCalls.count, 1)
        XCTAssertTrue(h.focusCalls.isEmpty)
    }

    // MARK: - Safety and boundaries

    func testInvalidOriginBinaryOrSocketDoesNotRunCommands() throws {
        // Invalid origin fields.
        let invalid = try makeHarness()
        invalid.origin = invalid.makeOrigin(
            ghosttyHint: false, tmuxExecutable: "relative/tmux")
        let invalidOutcome = invalid.run()
        XCTAssertEqual(invalidOutcome.result, .unavailable(.invalidPayload))
        XCTAssertEqual(invalidOutcome.exitCode, 11)
        XCTAssertTrue(invalid.tmuxCalls.isEmpty)
        XCTAssertTrue(invalid.osascriptCalls.isEmpty)

        // Missing executable.
        let missingBinary = try makeHarness()
        missingBinary.origin = missingBinary.makeOrigin(ghosttyHint: false)
        try FileManager.default.removeItem(atPath: missingBinary.tmuxPath)
        let binaryOutcome = missingBinary.run()
        XCTAssertEqual(binaryOutcome.result, .unavailable(.binaryUnavailable))
        XCTAssertEqual(binaryOutcome.exitCode, 11)
        XCTAssertTrue(missingBinary.tmuxCalls.isEmpty)

        // Socket removed.
        let missingSocket = try makeHarness()
        missingSocket.origin = missingSocket.makeOrigin(ghosttyHint: false)
        unlink(missingSocket.socketPath)
        let socketOutcome = missingSocket.run()
        XCTAssertEqual(socketOutcome.result, .unavailable(.socketUnavailable))
        XCTAssertEqual(socketOutcome.exitCode, 11)
        XCTAssertTrue(missingSocket.tmuxCalls.isEmpty)

        // Zero budget stops before any query.
        let noBudget = try makeHarness()
        noBudget.origin = noBudget.makeOrigin(ghosttyHint: false)
        let budgetOutcome = noBudget.run(budget: 0)
        XCTAssertEqual(budgetOutcome.result, .unavailable(.timeout))
        XCTAssertTrue(noBudget.tmuxCalls.isEmpty)
        XCTAssertTrue(noBudget.osascriptCalls.isEmpty)
    }

    func testGhosttyScriptUnavailableDoesNotMutateAndRespectsHint() throws {
        for (hint, expectedExit) in [(true, Int32(10)), (false, Int32(11))] {
            let h = try makeHarness()
            h.origin = h.makeOrigin(ghosttyHint: hint)
            h.enumerateResponses = [Harness.failed(status: 1)]

            let outcome = h.run()

            XCTAssertEqual(outcome.result, .unavailable(.scriptUnavailable))
            XCTAssertEqual(outcome.exitCode, expectedExit)
            XCTAssertTrue(h.switchCalls.isEmpty)
            XCTAssertTrue(h.focusCalls.isEmpty)
        }
    }

    // MARK: - Pure viewer selection

    func testSelectorNoViewer() {
        XCTAssertEqual(
            TmuxViewerSelector.select(
                targetSessionId: "$0", preferredClient: nil, clients: [], terminals: []),
            .noViewer)
        XCTAssertEqual(
            TmuxViewerSelector.select(
                targetSessionId: "$0", preferredClient: nil,
                clients: [client(Fx.tty1)], terminals: [term(Fx.uuid2, Fx.tty2)]),
            .noViewer)
    }

    func testSelectorSelectsOnlyViewerEvenWhenOnAnotherSession() throws {
        let result = TmuxViewerSelector.select(
            targetSessionId: "$0", preferredClient: nil,
            clients: [client(Fx.tty1, session: "$7")], terminals: [term(Fx.uuid1, Fx.tty1)])
        guard case .selected(let viewer) = result else {
            return XCTFail("expected selected, got \(result)")
        }
        XCTAssertEqual(viewer.client.tty, Fx.tty1)
        XCTAssertEqual(viewer.terminal.uuid, Fx.uuid1)
    }

    func testSelectorPrefersTargetSessionViewerOverOtherSessions() {
        let result = TmuxViewerSelector.select(
            targetSessionId: "$0",
            preferredClient: TmuxPreferredClient(tty: Fx.tty1, pid: 34567, created: 500),
            clients: [
                client(Fx.tty1, pid: 34567, created: 500, session: "$7"),
                client(Fx.tty2, pid: 34568, created: 501, session: "$0"),
            ],
            terminals: [term(Fx.uuid1, Fx.tty1), term(Fx.uuid2, Fx.tty2)])
        guard case .selected(let viewer) = result else {
            return XCTFail("expected selected, got \(result)")
        }
        XCTAssertEqual(viewer.client.tty, Fx.tty2)
    }

    func testSelectorUsesPreferredClientAmongMultipleOnTargetSession() {
        let preferred = TmuxPreferredClient(tty: Fx.tty2, pid: 34568, created: 501)
        let result = TmuxViewerSelector.select(
            targetSessionId: "$0", preferredClient: preferred,
            clients: [
                client(Fx.tty1, pid: 34567, created: 500, session: "$0"),
                client(Fx.tty2, pid: 34568, created: 501, session: "$0"),
            ],
            terminals: [term(Fx.uuid1, Fx.tty1), term(Fx.uuid2, Fx.tty2)])
        guard case .selected(let viewer) = result else {
            return XCTFail("expected selected, got \(result)")
        }
        XCTAssertEqual(viewer.client.tty, Fx.tty2)
        XCTAssertEqual(viewer.terminal.uuid, Fx.uuid2)
    }

    func testSelectorRequiresExactPreferredIdentityAndAllowsUniqueReplacement() {
        let terminals = [term(Fx.uuid1, Fx.tty1)]
        let clients = [client(Fx.tty1, pid: 99999, created: 600, session: "$0")]
        // Wrong pid/created → not the same client if tied.
        let mismatch = TmuxViewerSelector.select(
            targetSessionId: "$0",
            preferredClient: TmuxPreferredClient(tty: Fx.tty1, pid: 34567, created: 500),
            clients: clients, terminals: terminals)
        // But there is only one viewer, so it is selected as the unique replacement.
        guard case .selected(let viewer) = mismatch else {
            return XCTFail("expected selected, got \(mismatch)")
        }
        XCTAssertEqual(viewer.client.pid, 99999)

        // With two viewers, a mismatched preferred identity is ambiguous.
        let ambiguous = TmuxViewerSelector.select(
            targetSessionId: "$0",
            preferredClient: TmuxPreferredClient(tty: Fx.tty1, pid: 34567, created: 500),
            clients: [
                client(Fx.tty1, pid: 99999, created: 600, session: "$0"),
                client(Fx.tty2, pid: 34568, created: 501, session: "$0"),
            ],
            terminals: [term(Fx.uuid1, Fx.tty1), term(Fx.uuid2, Fx.tty2)])
        XCTAssertEqual(ambiguous, .ambiguousViewer)
    }

    func testSelectorUsesPreferredAmongOtherSessionViewersWhenNoneOnTarget() {
        let preferred = TmuxPreferredClient(tty: Fx.tty2, pid: 34568, created: 501)
        let result = TmuxViewerSelector.select(
            targetSessionId: "$0", preferredClient: preferred,
            clients: [
                client(Fx.tty1, pid: 34567, created: 500, session: "$7"),
                client(Fx.tty2, pid: 34568, created: 501, session: "$8"),
            ],
            terminals: [term(Fx.uuid1, Fx.tty1), term(Fx.uuid2, Fx.tty2)])
        guard case .selected(let viewer) = result else {
            return XCTFail("expected selected, got \(result)")
        }
        XCTAssertEqual(viewer.client.tty, Fx.tty2)
    }

    func testSelectorRejectsAmbiguityWithoutPreference() {
        let result = TmuxViewerSelector.select(
            targetSessionId: "$0", preferredClient: nil,
            clients: [
                client(Fx.tty1, pid: 34567, created: 500, session: "$0"),
                client(Fx.tty2, pid: 34568, created: 501, session: "$0"),
            ],
            terminals: [term(Fx.uuid1, Fx.tty1), term(Fx.uuid2, Fx.tty2)])
        XCTAssertEqual(result, .ambiguousViewer)
    }

    func testSelectorIgnoresNonInteractiveAndUnmappedClients() {
        let result = TmuxViewerSelector.select(
            targetSessionId: "$0",
            preferredClient: TmuxPreferredClient(tty: Fx.tty2, pid: 34568, created: 501),
            clients: [
                client(Fx.tty2, pid: 34568, created: 501, session: "$0", control: true),
                client(Fx.tty2, pid: 34568, created: 501, session: "$0", readonly: true),
                client(Fx.tty1, pid: 34567, created: 500, session: "$0"),
                client("/dev/ttys099", pid: 12, created: 13, session: "$0"),
            ],
            terminals: [term(Fx.uuid1, Fx.tty1)])
        guard case .selected(let viewer) = result else {
            return XCTFail("expected selected, got \(result)")
        }
        XCTAssertEqual(viewer.terminal.uuid, Fx.uuid1)
    }

    func testSelectorTreatsDuplicateClientTTYAsAmbiguousAndDropsConflictingTerminals() {
        let duplicateClients = TmuxViewerSelector.select(
            targetSessionId: "$0", preferredClient: nil,
            clients: [
                client(Fx.tty1, pid: 1, created: 1, session: "$0"),
                client(Fx.tty1, pid: 2, created: 2, session: "$0"),
            ],
            terminals: [term(Fx.uuid1, Fx.tty1)])
        XCTAssertEqual(duplicateClients, .noViewer)

        let conflictingTerminals = TmuxViewerSelector.select(
            targetSessionId: "$0", preferredClient: nil,
            clients: [client(Fx.tty1)],
            terminals: [
                term(Fx.uuid1, Fx.tty1),
                term(Fx.uuid2, Fx.tty1),
            ])
        XCTAssertEqual(conflictingTerminals, .noViewer)
    }

    // MARK: - Hidden entry

    func testEntryRejectsWrongArgumentsAndInvalidPayload() throws {
        let h = try makeHarness()
        var stderr = ""
        let noArgs = h.entryRun(arguments: []) { stderr += $0 }
        XCTAssertEqual(noArgs, 2)
        XCTAssertTrue(stderr.contains("invalid arguments"), stderr)

        stderr = ""
        let tooMany = h.entryRun(arguments: ["a", "b"]) { stderr += $0 }
        XCTAssertEqual(tooMany, 2)
        XCTAssertTrue(stderr.contains("invalid arguments"), stderr)

        stderr = ""
        let badPayload = h.entryRun(arguments: ["not-base64!!!"]) { stderr += $0 }
        XCTAssertEqual(badPayload, 11)
        XCTAssertTrue(stderr.contains("invalid payload"), stderr)
        XCTAssertTrue(h.tmuxCalls.isEmpty)
        XCTAssertTrue(h.osascriptCalls.isEmpty)
    }

    func testEntryReportsExitCodesAndConciseDiagnostics() throws {
        // exact → 0
        let exact = try makeHarness()
        var stderr = ""
        let exactToken = try XCTUnwrap(exact.origin.encodedToken())
        let exactCode = exact.entryRun(arguments: [exactToken]) { stderr += $0 }
        XCTAssertEqual(exactCode, 0)
        XCTAssertEqual(stderr, "tmux-reactivate: exact\n")

        // noViewer without hint → 11
        let noViewer = try makeHarness()
        noViewer.origin = noViewer.makeOrigin(ghosttyHint: false, preferredClient: nil)
        noViewer.enumerateResponses = [Harness.ok("")]
        stderr = ""
        let noViewerToken = try XCTUnwrap(noViewer.origin.encodedToken())
        let noViewerCode = noViewer.entryRun(arguments: [noViewerToken]) { stderr += $0 }
        XCTAssertEqual(noViewerCode, 11)
        XCTAssertEqual(stderr, "tmux-reactivate: unavailable(noViewer)\n")
        XCTAssertFalse(stderr.contains(noViewerToken))
        XCTAssertFalse(stderr.contains(noViewer.socketPath))

        // ambiguous viewers without hint → 10 due to viewer evidence
        let ambiguous = try makeHarness()
        ambiguous.origin = ambiguous.makeOrigin(ghosttyHint: false, preferredClient: nil)
        ambiguous.clientResponses = [
            Harness.ok(
                Harness.clientLine(tty: Fx.tty1, pid: 34567, created: 500, session: "$0") + "\n"
                    + Harness.clientLine(tty: Fx.tty2, pid: 34568, created: 501, session: "$0")
                    + "\n")
        ]
        ambiguous.enumerateResponses = [
            Harness.ok("\(Fx.uuid1)|\(Fx.tty1)\n\(Fx.uuid2)|\(Fx.tty2)\n")
        ]
        stderr = ""
        let ambiguousCode = ambiguous.entryRun(
            arguments: [try XCTUnwrap(ambiguous.origin.encodedToken())]) { stderr += $0 }
        XCTAssertEqual(ambiguousCode, 10)
        XCTAssertEqual(stderr, "tmux-reactivate: unavailable(ambiguousViewer)\n")

        // focus failure → partial exit 10
        let focusFail = try makeHarness()
        focusFail.focusResponse = Harness.failed(status: 1)
        stderr = ""
        let focusCode = focusFail.entryRun(
            arguments: [try XCTUnwrap(focusFail.origin.encodedToken())]) { stderr += $0 }
        XCTAssertEqual(focusCode, 10)
        XCTAssertEqual(stderr, "tmux-reactivate: partial(focusFailed)\n")
    }
}
