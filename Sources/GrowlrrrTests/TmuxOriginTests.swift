import XCTest
import GrowlrrrCore

final class TmuxOriginTests: XCTestCase {

    private var tempDir: URL!
    private var binDir: URL!
    private var tmuxPath: String!
    private var openSockets: [(fd: Int32, path: String)] = []

    private let socket = "/private/tmp/tmux-501/default"
    private let serverPid = 1234
    private let serverStart = 1798550000
    private let panePid = 2222

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("growlrrr-tmux-origin-\(UUID().uuidString)")
        binDir = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let tmux = try makeExecutable(named: "tmux", in: binDir)
        tmuxPath = tmux.path
    }

    override func tearDownWithError() throws {
        for socket in openSockets {
            close(socket.fd)
            unlink(socket.path)
        }
        openSockets = []
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeUnixSocket(path: String? = nil) throws -> String {
        let socketPath = path ?? "/tmp/grrr-test-\(UUID().uuidString.prefix(8))"
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("cannot create socket") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw XCTSkip("socket path too long")
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { buffer in
                for (index, byte) in pathBytes.enumerated() {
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
            throw XCTSkip("cannot bind socket at \(socketPath)")
        }
        openSockets.append((fd, socketPath))
        return socketPath
    }

    // MARK: - Helpers

    private final class FakeRunner {
        struct Call {
            let executable: String
            let arguments: [String]
            let timeout: TimeInterval?
        }

        private(set) var calls: [Call] = []
        var respond: (Call) -> Data?

        init(_ respond: @escaping (Call) -> Data? = { _ in nil }) {
            self.respond = respond
        }

        func run(_ executable: String, _ arguments: [String], _ timeout: TimeInterval?) -> Data? {
            let call = Call(executable: executable, arguments: arguments, timeout: timeout)
            calls.append(call)
            return respond(call)
        }
    }

    private func makeExecutable(named name: String, in directory: URL, mode: Int = 0o755) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
        return url
    }

    private func makeContext(
        environment: [String: String],
        tty: String? = nil,
        parentApp: URL? = nil,
        growlrrrExecutable: URL? = nil,
        runner: FakeRunner
    ) -> AdapterContext {
        AdapterContext(
            environment: environment,
            tty: tty,
            stateDirectory: tempDir,
            parentApp: { parentApp },
            growlrrrExecutable: growlrrrExecutable,
            run: { runner.run($0, $1, $2) })
    }

    private func baseEnvironment(hint: String = "0", extra: [String: String] = [:]) -> [String: String] {
        var env: [String: String] = [
            "TERM_PROGRAM": "tmux",
            "TMUX": "\(socket),\(serverPid),\(hint)",
            "TMUX_PANE": "%12",
            "PATH": binDir.path,
        ]
        env.merge(extra) { _, new in new }
        return env
    }

    private func paneRow(
        serverPid: Int? = nil,
        startTime: Int? = nil,
        uid: Int? = nil,
        session: String = "$0",
        window: String = "@1",
        pane: String = "%12",
        panePid: Int? = nil,
        dead: Int = 0,
        tty: String = "/dev/ttys015"
    ) -> String {
        [
            String(serverPid ?? self.serverPid),
            String(startTime ?? serverStart),
            String(uid ?? Int(getuid())),
            session,
            window,
            pane,
            String(panePid ?? self.panePid),
            String(dead),
            tty,
        ].joined(separator: "|")
    }

    private func clientRow(
        tty: String = "/dev/ttys003",
        pid: Int = 34567,
        created: Int = 500,
        session: String = "$0",
        control: Int = 0,
        readonly: Int = 0
    ) -> String {
        [tty, String(pid), String(created), session, String(control), String(readonly)]
            .joined(separator: "|")
    }

    private func data(_ lines: [String]) -> Data {
        Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private func capture(
        environment: [String: String]? = nil,
        panes: [String],
        clients: [String]? = nil,
        validateSocket: @escaping (String) -> Bool = { _ in true },
        runner: FakeRunner? = nil
    ) -> (TmuxOrigin?, FakeRunner) {
        let runner = runner ?? FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data(panes)
            }
            if call.arguments.contains("list-clients") {
                return clients.map { self.data($0) }
            }
            return nil
        }
        let env = environment ?? baseEnvironment()
        let context = makeContext(environment: env, runner: runner)
        let origin = TmuxOrigin.capture(
            in: context, validateSocket: validateSocket)
        return (origin, runner)
    }

    // MARK: - Candidate and hint rules

    func testCandidateMatrix() {
        let yes: [(String, [String: String])] = [
            ("ghostty+TMUX", ["TERM_PROGRAM": "ghostty", "TMUX": "x"]),
            ("ghostty+TMUX_PANE", ["TERM_PROGRAM": "ghostty", "TMUX_PANE": "%1"]),
            ("tmux+both", ["TERM_PROGRAM": "tmux", "TMUX": "x", "TMUX_PANE": "%1"]),
            ("missing+both", ["TMUX": "x", "TMUX_PANE": "%1"]),
            ("empty+both", ["TERM_PROGRAM": "", "TMUX": "x", "TMUX_PANE": "%1"]),
            ("one-marker", ["TERM_PROGRAM": "tmux", "TMUX": "x"]),
        ]
        for (name, env) in yes {
            XCTAssertTrue(TmuxOrigin.isCandidate(environment: env), name)
        }

        let no: [(String, [String: String])] = [
            ("ghostty only", ["TERM_PROGRAM": "ghostty"]),
            ("tmux only", ["TERM_PROGRAM": "tmux"]),
            ("empty only", ["TERM_PROGRAM": ""]),
            ("nothing", [:]),
            ("empty markers", ["TERM_PROGRAM": "tmux", "TMUX": "", "TMUX_PANE": ""]),
            ("iTerm+both", ["TERM_PROGRAM": "iTerm.app", "TMUX": "x", "TMUX_PANE": "%1"]),
            ("Terminal+both", ["TERM_PROGRAM": "Apple_Terminal", "TMUX": "x", "TMUX_PANE": "%1"]),
            ("Warp+both", ["TERM_PROGRAM": "WarpTerminal", "TMUX": "x", "TMUX_PANE": "%1"]),
            ("vscode+both", ["TERM_PROGRAM": "vscode", "TMUX": "x", "TMUX_PANE": "%1"]),
        ]
        for (name, env) in no {
            XCTAssertFalse(TmuxOrigin.isCandidate(environment: env), name)
        }
    }

    func testGhosttyHint() {
        XCTAssertTrue(TmuxOrigin.ghosttyHint(environment: ["TERM_PROGRAM": "ghostty"]))
        XCTAssertTrue(TmuxOrigin.ghosttyHint(environment: [
            "TERM_PROGRAM": "tmux",
            "GHOSTTY_RESOURCES_DIR": "/Applications/Ghostty.app/Contents/Resources/ghostty",
        ]))
        XCTAssertFalse(TmuxOrigin.ghosttyHint(environment: ["TERM_PROGRAM": "tmux"]))
        XCTAssertFalse(TmuxOrigin.ghosttyHint(environment: ["GHOSTTY_RESOURCES_DIR": ""]))
        XCTAssertFalse(TmuxOrigin.ghosttyHint(environment: [:]))
    }

    // MARK: - Environment parsing

    func testParsesTmuxEnvironment() throws {
        let env = TmuxOrigin.parseEnvironment([
            "TMUX": "\(socket),24703,0",
            "TMUX_PANE": "%5",
        ])
        let parsed = try XCTUnwrap(env)
        XCTAssertEqual(parsed.socketPath, socket)
        XCTAssertEqual(parsed.serverPid, 24703)
        XCTAssertEqual(parsed.sessionHint, "$0")
        XCTAssertEqual(parsed.paneId, "%5")
    }

    func testSplitsTmuxFromRightSoSocketMayContainCommasSpacesAndQuotes() throws {
        let env = TmuxOrigin.parseEnvironment([
            "TMUX": "/tmp/a,b,c,123,42",
            "TMUX_PANE": "%0",
        ])
        let parsed = try XCTUnwrap(env)
        XCTAssertEqual(parsed.socketPath, "/tmp/a,b,c")
        XCTAssertEqual(parsed.serverPid, 123)
        XCTAssertEqual(parsed.sessionHint, "$42")
        XCTAssertEqual(parsed.paneId, "%0")

        let weird = TmuxOrigin.parseEnvironment([
            "TMUX": "/tmp/we ird 'sock',55,007",
            "TMUX_PANE": "%12",
        ])
        let weirdParsed = try XCTUnwrap(weird)
        XCTAssertEqual(weirdParsed.socketPath, "/tmp/we ird 'sock'")
        XCTAssertEqual(weirdParsed.serverPid, 55)
        XCTAssertEqual(weirdParsed.sessionHint, "$7")
    }

    func testInvalidSessionHintIsIgnored() throws {
        for hint in ["x", "", "-1", "1.5", "99999999999999999999999"] {
            let parsed = try XCTUnwrap(TmuxOrigin.parseEnvironment([
                "TMUX": "\(socket),12,\(hint)",
                "TMUX_PANE": "%1",
            ]), "hint \(hint)")
            XCTAssertNil(parsed.sessionHint, "hint \(hint)")
        }
    }

    func testRejectsInvalidEnvironment() {
        let invalid: [(String, [String: String])] = [
            ("missing all", [:]),
            ("missing pane", ["TMUX": "\(socket),1,0"]),
            ("missing tmux", ["TMUX_PANE": "%1"]),
            ("empty tmux", ["TMUX": "", "TMUX_PANE": "%1"]),
            ("empty pane", ["TMUX": "\(socket),1,0", "TMUX_PANE": ""]),
            ("no comma", ["TMUX": socket, "TMUX_PANE": "%1"]),
            ("one comma", ["TMUX": "\(socket),1", "TMUX_PANE": "%1"]),
            ("zero pid", ["TMUX": "\(socket),0,0", "TMUX_PANE": "%1"]),
            ("negative pid", ["TMUX": "\(socket),-1,0", "TMUX_PANE": "%1"]),
            ("non numeric pid", ["TMUX": "\(socket),abc,0", "TMUX_PANE": "%1"]),
            ("huge pid", ["TMUX": "\(socket),99999999999999999999,0", "TMUX_PANE": "%1"]),
            ("relative socket", ["TMUX": "tmp/sock,1,0", "TMUX_PANE": "%1"]),
            ("empty socket", ["TMUX": ",1,0", "TMUX_PANE": "%1"]),
            ("newline socket", ["TMUX": "/tmp/a\nb,1,0", "TMUX_PANE": "%1"]),
            ("huge socket", ["TMUX": "/tmp/" + String(repeating: "a", count: 4100) + ",1,0", "TMUX_PANE": "%1"]),
            ("pane no percent", ["TMUX": "\(socket),1,0", "TMUX_PANE": "12"]),
            ("pane percent only", ["TMUX": "\(socket),1,0", "TMUX_PANE": "%"]),
            ("pane letter", ["TMUX": "\(socket),1,0", "TMUX_PANE": "%1a"]),
            ("pane negative", ["TMUX": "\(socket),1,0", "TMUX_PANE": "%-1"]),
            ("pane too long", ["TMUX": "\(socket),1,0", "TMUX_PANE": "%1234567890"]),
            ("pane overflow", ["TMUX": "\(socket),1,0", "TMUX_PANE": "%2147483648"]),
        ]
        for (name, env) in invalid {
            XCTAssertNil(TmuxOrigin.parseEnvironment(env), name)
        }
    }

    // MARK: - tmux executable resolution

    func testFindsTmuxFromAbsolutePathEntries() throws {
        let env = ["PATH": "\(binDir.path)"]
        XCTAssertEqual(TmuxOrigin.findTmuxExecutable(environment: env), tmuxPath)
        XCTAssertTrue(TmuxOrigin.validateTmuxExecutable(tmuxPath))
    }

    func testSkipsRelativeAndMissingPathEntries() throws {
        let missing = tempDir.appendingPathComponent("missing").path
        let env = ["PATH": "relative/dir:\(missing):\(binDir.path)/"]
        XCTAssertEqual(TmuxOrigin.findTmuxExecutable(environment: env), tmuxPath)
    }

    func testSkipsInvalidTmuxOnPathAndUsesNextSafeCandidate() throws {
        let firstDir = tempDir.appendingPathComponent("first")
        try FileManager.default.createDirectory(at: firstDir, withIntermediateDirectories: true)
        let bad = try makeExecutable(named: "tmux", in: firstDir, mode: 0o644)
        let env = ["PATH": "\(firstDir.path):\(binDir.path)"]
        XCTAssertEqual(TmuxOrigin.findTmuxExecutable(environment: env), tmuxPath)
        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable(bad.path))
        XCTAssertNil(TmuxOrigin.findTmuxExecutable(environment: ["PATH": firstDir.path]))
    }

    func testRejectsUnsafeTmuxFiles() throws {
        let groupWritableDir = tempDir.appendingPathComponent("gw")
        try FileManager.default.createDirectory(at: groupWritableDir, withIntermediateDirectories: true)
        let groupWritable = try makeExecutable(named: "tmux", in: groupWritableDir, mode: 0o775)
        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable(groupWritable.path))

        let worldWritableDir = tempDir.appendingPathComponent("ww")
        try FileManager.default.createDirectory(at: worldWritableDir, withIntermediateDirectories: true)
        let worldWritable = try makeExecutable(named: "tmux", in: worldWritableDir, mode: 0o777)
        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable(worldWritable.path))

        let wrongName = try makeExecutable(named: "not-tmux", in: tempDir)
        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable(wrongName.path))

        let dirNamedTmux = tempDir.appendingPathComponent("dir")
        try FileManager.default.createDirectory(
            at: dirNamedTmux.appendingPathComponent("tmux"), withIntermediateDirectories: true)
        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable(dirNamedTmux.appendingPathComponent("tmux").path))

        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable("relative/tmux"))
        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable("/nonexistent/tmux"))
    }

    func testFollowsHomebrewStyleSymlink() throws {
        let cellarDir = tempDir.appendingPathComponent("cellar")
        try FileManager.default.createDirectory(at: cellarDir, withIntermediateDirectories: true)
        let real = try makeExecutable(named: "tmux", in: cellarDir)
        let linkDir = tempDir.appendingPathComponent("linkbin")
        try FileManager.default.createDirectory(at: linkDir, withIntermediateDirectories: true)
        let link = linkDir.appendingPathComponent("tmux")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)

        XCTAssertTrue(TmuxOrigin.validateTmuxExecutable(link.path))
        XCTAssertEqual(
            TmuxOrigin.findTmuxExecutable(environment: ["PATH": linkDir.path]), link.path)

        let echoLink = linkDir.appendingPathComponent("tmux2")
        try FileManager.default.createSymbolicLink(atPath: echoLink.path, withDestinationPath: "/bin/echo")
        let namedTmux = linkDir.appendingPathComponent("tmux")
        try FileManager.default.removeItem(at: namedTmux)
        try FileManager.default.createSymbolicLink(atPath: namedTmux.path, withDestinationPath: "/bin/echo")
        XCTAssertFalse(TmuxOrigin.validateTmuxExecutable(namedTmux.path))
    }

    func testRejectsMissingOrEmptyPath() {
        XCTAssertNil(TmuxOrigin.findTmuxExecutable(environment: [:]))
        XCTAssertNil(TmuxOrigin.findTmuxExecutable(environment: ["PATH": ""]))
    }

    // MARK: - Socket validation

    func testValidatesLocalUnixSocket() {
        let dir = URL(fileURLWithPath: "/tmp")
        let socketPath = dir.appendingPathComponent("growlrrr-sock-\(UUID().uuidString.prefix(8))").path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer {
            close(fd)
            unlink(socketPath)
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(socketPath.utf8CString)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { buffer in
                for (index, byte) in pathBytes.enumerated() {
                    buffer[index] = byte
                }
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                Darwin.bind(fd, addr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)

        XCTAssertTrue(TmuxOrigin.isValidLocalSocket(socketPath))

        let link = socketPath + "-link"
        try? FileManager.default.removeItem(atPath: link)
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: socketPath)
        defer { unlink(link) }
        XCTAssertFalse(TmuxOrigin.isValidLocalSocket(link))

        let regular = dir.appendingPathComponent("growlrrr-regular-\(UUID().uuidString.prefix(8))").path
        FileManager.default.createFile(atPath: regular, contents: Data())
        defer { unlink(regular) }
        XCTAssertFalse(TmuxOrigin.isValidLocalSocket(regular))
        XCTAssertFalse(TmuxOrigin.isValidLocalSocket("/nonexistent/socket"))
        XCTAssertFalse(TmuxOrigin.isValidLocalSocket("relative/socket"))
    }

    // MARK: - Capture

    func testCaptureHappyPath() throws {
        let preferredClientEnv = clientRow(tty: "/dev/ttys003", pid: 34567, created: 500, session: "$1")
        let otherClient = clientRow(tty: "/dev/ttys004", pid: 34568, created: 501, session: "$0")
        let controlClient = clientRow(tty: "/dev/ttys005", pid: 34569, created: 502, session: "$1", control: 1)
        let panes = [
            paneRow(session: "$0", window: "@1", pane: "%12"),
            paneRow(session: "$1", window: "@1", pane: "%12"),
            paneRow(session: "$0", window: "@0", pane: "%3", panePid: 3333, tty: "/dev/ttys010"),
        ]
        let (origin, runner) = capture(
            environment: baseEnvironment(hint: "1", extra: [
                "GHOSTTY_RESOURCES_DIR": "/Applications/Ghostty.app/Contents/Resources/ghostty",
            ]),
            panes: panes,
            clients: [preferredClientEnv, otherClient, controlClient])

        let captured = try XCTUnwrap(origin)
        XCTAssertEqual(captured.version, 1)
        XCTAssertEqual(captured.tmuxExecutable, tmuxPath)
        XCTAssertEqual(captured.socketPath, socket)
        XCTAssertEqual(captured.serverPid, serverPid)
        XCTAssertEqual(captured.serverStartTime, serverStart)
        XCTAssertEqual(captured.serverUid, Int(getuid()))
        XCTAssertEqual(captured.paneId, "%12")
        XCTAssertEqual(captured.panePid, panePid)
        XCTAssertEqual(captured.preferredSessionId, "$1")
        XCTAssertEqual(captured.capturedWindowId, "@1")
        XCTAssertTrue(captured.ghosttyHint)
        XCTAssertEqual(
            captured.preferredClient,
            TmuxPreferredClient(tty: "/dev/ttys003", pid: 34567, created: 500))
        XCTAssertTrue(captured.validate())

        XCTAssertEqual(runner.calls.count, 2)
        let paneCall = runner.calls[0]
        XCTAssertEqual(paneCall.executable, tmuxPath)
        XCTAssertEqual(paneCall.arguments.prefix(4), ["-N", "-S", socket, "list-panes"])
        XCTAssertTrue(paneCall.arguments.contains("-a"))
        XCTAssertTrue(paneCall.arguments.contains("-F"))
        XCTAssertNotNil(paneCall.timeout)
        XCTAssertLessThanOrEqual(paneCall.timeout ?? 99, 0.75)
        XCTAssertGreaterThan(paneCall.timeout ?? 0, 0)

        let clientCall = runner.calls[1]
        XCTAssertEqual(clientCall.arguments.prefix(4), ["-N", "-S", socket, "list-clients"])
        XCTAssertTrue(clientCall.arguments.contains("-F"))

        // 发送阶段不做 switch/focus，也不读前台 Ghostty terminal。
        for call in runner.calls {
            XCTAssertFalse(call.executable.contains("osascript"))
            XCTAssertFalse(call.arguments.contains("switch-client"))
            XCTAssertFalse(call.arguments.joined(separator: " ").contains("focused terminal"))
        }
    }

    func testCaptureSingleLinkWithoutValidHintUsesThatSession() throws {
        let (origin, _) = capture(
            environment: baseEnvironment(hint: "9"),
            panes: [paneRow(session: "$4", window: "@7")],
            clients: [clientRow(tty: "/dev/ttys003", session: "$4")])
        let captured = try XCTUnwrap(origin)
        XCTAssertEqual(captured.preferredSessionId, "$4")
        XCTAssertEqual(captured.capturedWindowId, "@7")
        XCTAssertEqual(captured.preferredClient?.tty, "/dev/ttys003")
    }

    func testCaptureMultipleLinksWithoutValidHintLeavesSessionUnknown() throws {
        let (origin, _) = capture(
            environment: baseEnvironment(hint: "9"),
            panes: [
                paneRow(session: "$0", window: "@1"),
                paneRow(session: "$1", window: "@1"),
            ],
            clients: [clientRow(tty: "/dev/ttys003", session: "$0")])
        let captured = try XCTUnwrap(origin)
        XCTAssertNil(captured.preferredSessionId)
        XCTAssertEqual(captured.capturedWindowId, "@1")
        XCTAssertNil(captured.preferredClient)
    }

    func testCapturePreferredClientRequiresExactlyOneInteractiveClientOnPreferredSession() throws {
        // 两个交互 client 同 session → 不猜
        let (twoClients, _) = capture(
            panes: [paneRow(session: "$0")],
            clients: [
                clientRow(tty: "/dev/ttys003", pid: 1, session: "$0"),
                clientRow(tty: "/dev/ttys004", pid: 2, session: "$0"),
            ])
        XCTAssertNotNil(twoClients)
        XCTAssertNil(twoClients?.preferredClient)

        // 只有一个 client，且在首选 session → 记录
        let (oneClient, _) = capture(
            panes: [
                paneRow(session: "$0", window: "@1"),
                paneRow(session: "$1", window: "@1"),
            ],
            clients: [
                clientRow(tty: "/dev/ttys003", pid: 1, session: "$1"),
                clientRow(tty: "/dev/ttys004", pid: 2, session: "$0"),
            ])
        XCTAssertEqual(oneClient?.preferredSessionId, "$0")
        XCTAssertEqual(oneClient?.preferredClient?.tty, "/dev/ttys004")

        // 只有 control-mode/readonly client → 不算
        let (controlOnly, _) = capture(
            panes: [paneRow(session: "$0")],
            clients: [
                clientRow(tty: "/dev/ttys003", pid: 1, session: "$0", control: 1),
                clientRow(tty: "/dev/ttys004", pid: 2, session: "$0", readonly: 1),
            ])
        XCTAssertNotNil(controlOnly)
        XCTAssertNil(controlOnly?.preferredClient)
    }

    func testCaptureKeepsOriginWhenClientQueryFailsOrIsMalformed() throws {
        let runner = FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data([self.paneRow(session: "$0")])
            }
            return nil
        }
        let context = makeContext(environment: baseEnvironment(), runner: runner)
        let noClients = try XCTUnwrap(TmuxOrigin.capture(in: context, validateSocket: { _ in true }))
        XCTAssertNil(noClients.preferredClient)
        XCTAssertEqual(noClients.preferredSessionId, "$0")

        let malformedRunner = FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data([self.paneRow(session: "$0")])
            }
            return Data("garbage\n".utf8)
        }
        let context2 = makeContext(environment: baseEnvironment(), runner: malformedRunner)
        let malformedClients = try XCTUnwrap(
            TmuxOrigin.capture(in: context2, validateSocket: { _ in true }))
        XCTAssertNil(malformedClients.preferredClient)
        XCTAssertEqual(malformedClients.preferredSessionId, "$0")
    }

    func testCaptureRejectsStaleOrInvalidPaneRecords() {
        let cases: [(String, [String])] = [
            ("dead pane", [paneRow(dead: 1)]),
            ("empty target tty", [paneRow(tty: "")]),
            ("invalid target tty", [paneRow(tty: "ttys015")]),
            ("server pid mismatch", [paneRow(serverPid: 999)]),
            ("uid mismatch", [paneRow(uid: Int(getuid()) + 1)]),
            ("pane pid conflict", [
                paneRow(panePid: 2222),
                paneRow(panePid: 2223),
            ]),
            ("start time conflict", [
                paneRow(startTime: 100),
                paneRow(startTime: 101),
            ]),
            ("window conflict within session", [
                paneRow(session: "$0", window: "@1"),
                paneRow(session: "$0", window: "@2"),
            ]),
            ("invalid pane id", [paneRow(pane: "12")]),
            ("invalid session id", [paneRow(session: "0")]),
            ("invalid window id", [paneRow(window: "1")]),
            ("wrong field count", ["1|2|3"]),
            ("non numeric field", [paneRow().replacingOccurrences(of: "|\(panePid)|", with: "|abc|")]),
            ("empty output", []),
            ("malformed line among valid", [
                paneRow(),
                "bad-line",
            ]),
        ]
        for (name, panes) in cases {
            let (origin, runner) = capture(
                panes: panes, clients: [clientRow()])
            XCTAssertNil(origin, name)
            XCTAssertLessThanOrEqual(runner.calls.count, 2, name)
        }
    }

    func testCaptureDoesNotQueryTmuxWhenSocketOrBinaryIsUnavailable() {
        let runner = FakeRunner { _ in self.data([self.paneRow()]) }
        let context = makeContext(environment: baseEnvironment(), runner: runner)
        XCTAssertNil(TmuxOrigin.capture(in: context, validateSocket: { _ in false }))
        XCTAssertTrue(runner.calls.isEmpty)

        var env = baseEnvironment()
        env["PATH"] = tempDir.appendingPathComponent("empty").path
        let contextNoTmux = makeContext(environment: env, runner: runner)
        XCTAssertNil(TmuxOrigin.capture(in: contextNoTmux, validateSocket: { _ in true }))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testDeadPaneWithEmptyPanePidIsParsedButNeverMatchesTarget() throws {
        let deadLine =
            "\(serverPid)|\(serverStart)|\(Int(getuid()))|$0|@0|%99||1|/dev/ttys094"
        let parsed = try XCTUnwrap(TmuxPaneRecord.parse(data([deadLine])))
        XCTAssertEqual(parsed.count, 1)
        XCTAssertTrue(parsed[0].paneDead)
        XCTAssertEqual(parsed[0].panePid, 0)

        // 目标是 dead pane 时仍拒绝
        let (deadTarget, _) = capture(panes: [deadLine], clients: [clientRow()])
        XCTAssertNil(deadTarget)

        // 无关 dead pane 的空 pane_pid 不应破坏 live 目标的 capture
        let live = paneRow(session: "$0", window: "@1", pane: "%12")
        let (origin, _) = capture(panes: [live, deadLine], clients: [clientRow()])
        XCTAssertEqual(origin?.paneId, "%12")
        XCTAssertEqual(origin?.panePid, panePid)
    }

    func testControlModeClientWithoutTTYDoesNotBreakParsingOrCapture() throws {
        let controlLine = "|91000|1798595818|$0|1|0"
        let parsed = try XCTUnwrap(TmuxClientRecord.parse(data([controlLine, clientRow()])))
        XCTAssertEqual(parsed.count, 2)
        XCTAssertTrue(parsed[0].controlMode)
        XCTAssertFalse(parsed[0].isInteractive)

        let (origin, _) = capture(
            panes: [paneRow(session: "$0")],
            clients: [controlLine, clientRow(tty: "/dev/ttys003", pid: 34567, created: 500, session: "$0")])
        let captured = try XCTUnwrap(origin)
        XCTAssertEqual(captured.preferredClient?.tty, "/dev/ttys003")

        // Interactive client with no TTY is still invalid.
        XCTAssertNil(TmuxClientRecord.parse(data(["|91000|1798595818|$0|0|0"])))
    }

    func testCaptureHandlesNoTrailingNewlineAndEmptyClientsOutput() throws {
        let panes = Data(paneRow(session: "$0").utf8)
        let runner = FakeRunner { call in
            if call.arguments.contains("list-panes") { return panes }
            return Data()
        }
        let context = makeContext(environment: baseEnvironment(), runner: runner)
        let origin = try XCTUnwrap(TmuxOrigin.capture(in: context, validateSocket: { _ in true }))
        XCTAssertEqual(origin.paneId, "%12")
        XCTAssertNil(origin.preferredClient)
    }

    // MARK: - Payload

    private func sampleOrigin(
        version: Int = 1,
        tmuxExecutable: String = "/opt/homebrew/bin/tmux",
        socketPath: String = "/private/tmp/tmux-501/default",
        serverPid: Int = 1234,
        serverStartTime: Int = 1798550000,
        serverUid: Int = 501,
        paneId: String = "%12",
        panePid: Int = 2222,
        preferredSessionId: String? = "$2",
        capturedWindowId: String? = "@5",
        ghosttyHint: Bool = true,
        preferredClient: TmuxPreferredClient? = TmuxPreferredClient(
            tty: "/dev/ttys003", pid: 34567, created: 1798550100)
    ) -> TmuxOrigin {
        TmuxOrigin(
            version: version,
            tmuxExecutable: tmuxExecutable,
            socketPath: socketPath,
            serverPid: serverPid,
            serverStartTime: serverStartTime,
            serverUid: serverUid,
            paneId: paneId,
            panePid: panePid,
            preferredSessionId: preferredSessionId,
            capturedWindowId: capturedWindowId,
            ghosttyHint: ghosttyHint,
            preferredClient: preferredClient)
    }

    func testPayloadRoundTrip() throws {
        let origin = sampleOrigin()
        let token = try XCTUnwrap(origin.encodedToken())
        XCTAssertFalse(token.contains("\n"))
        XCTAssertFalse(token.contains(" "))
        XCTAssertLessThanOrEqual(token.utf8.count, 10928)
        XCTAssertEqual(TmuxOrigin.decode(token: token), origin)
    }

    func testPayloadRejectsMalformedTokensAndOversizedOrUnknownPayloads() throws {
        let valid = try XCTUnwrap(sampleOrigin().encodedToken())
        XCTAssertNil(TmuxOrigin.decode(token: valid + "\n"))
        XCTAssertNil(TmuxOrigin.decode(token: " " + valid))
        XCTAssertNil(TmuxOrigin.decode(token: "not-base64!!!"))
        XCTAssertNil(TmuxOrigin.decode(token: Data("{}".utf8).base64EncodedString()))
        XCTAssertNil(TmuxOrigin.decode(token: Data("not json".utf8).base64EncodedString()))

        let json = String(decoding: try XCTUnwrap(Data(base64Encoded: valid)), as: UTF8.self)
        let versionTwo = json.replacingOccurrences(of: "\"version\":1", with: "\"version\":2")
        XCTAssertNotEqual(versionTwo, json)
        XCTAssertNil(TmuxOrigin.decode(token: Data(versionTwo.utf8).base64EncodedString()))

        let missingField = json.replacingOccurrences(of: ",\"ghosttyHint\":true", with: "")
        XCTAssertNil(TmuxOrigin.decode(token: Data(missingField.utf8).base64EncodedString()))

        let huge = String(repeating: "a", count: 9000)
        let oversizedJSON =
            #"{"version":1,"tmuxExecutable":"/opt/homebrew/bin/tmux","socketPath":"/tmp/\#(huge)","serverPid":1,"serverStartTime":1,"serverUid":501,"paneId":"%1","panePid":2,"ghosttyHint":false}"#
        XCTAssertNil(TmuxOrigin.decode(token: Data(oversizedJSON.utf8).base64EncodedString()))
    }

    func testPayloadValidationRejectsBadFields() {
        let invalid: [TmuxOrigin] = [
            sampleOrigin(version: 2),
            sampleOrigin(tmuxExecutable: "relative/tmux"),
            sampleOrigin(tmuxExecutable: "/opt/homebrew/bin/not-tmux"),
            sampleOrigin(socketPath: "relative/socket"),
            sampleOrigin(socketPath: "/tmp/a\nb"),
            sampleOrigin(serverPid: 0),
            sampleOrigin(serverPid: -1),
            sampleOrigin(serverStartTime: -1),
            sampleOrigin(serverUid: -1),
            sampleOrigin(paneId: "12"),
            sampleOrigin(paneId: "%"),
            sampleOrigin(panePid: 0),
            sampleOrigin(preferredSessionId: "2"),
            sampleOrigin(capturedWindowId: "5"),
            sampleOrigin(preferredClient: TmuxPreferredClient(tty: "ttys003", pid: 1, created: 1)),
            sampleOrigin(preferredClient: TmuxPreferredClient(tty: "/dev/ttys003", pid: 0, created: 1)),
            sampleOrigin(preferredClient: TmuxPreferredClient(tty: "/dev/ttys003", pid: 1, created: -1)),
        ]
        for origin in invalid {
            XCTAssertFalse(origin.validate())
            XCTAssertNil(origin.encodedToken())
        }
        // decode 也必须走同样校验
        let json = #"{"version":1,"tmuxExecutable":"relative/tmux","socketPath":"/tmp/s","serverPid":1,"serverStartTime":1,"serverUid":501,"paneId":"%1","panePid":2,"ghosttyHint":false}"#
        XCTAssertNil(TmuxOrigin.decode(token: Data(json.utf8).base64EncodedString()))
    }

    func testPayloadAllowsOptionalFieldsToBeAbsent() {
        let origin = sampleOrigin(preferredSessionId: nil, capturedWindowId: nil, preferredClient: nil)
        XCTAssertTrue(origin.validate())
        let token = origin.encodedToken()
        XCTAssertNotNil(token)
        XCTAssertEqual(TmuxOrigin.decode(token: token!), origin)
    }

    // MARK: - TmuxAdapter click command

    func testTmuxAdapterMatchesGhosttyMutuallyExclusively() {
        let ghostty = GhosttyAdapter()
        let tmux = TmuxAdapter()
        let cases: [(String, [String: String], Bool, Bool)] = [
            ("plain ghostty", ["TERM_PROGRAM": "ghostty"], true, false),
            ("ghostty+markers", ["TERM_PROGRAM": "ghostty", "TMUX": "x", "TMUX_PANE": "%1"], false, true),
            ("tmux+markers", ["TERM_PROGRAM": "tmux", "TMUX": "x", "TMUX_PANE": "%1"], false, true),
            ("tmux only", ["TERM_PROGRAM": "tmux"], false, false),
            ("markers only", ["TMUX": "x", "TMUX_PANE": "%1"], false, true),
            ("iTerm+markers", ["TERM_PROGRAM": "iTerm.app", "TMUX": "x", "TMUX_PANE": "%1"], false, false),
        ]
        for (name, env, ghosttyApplies, tmuxApplies) in cases {
            let runner = FakeRunner()
            let context = makeContext(environment: env, runner: runner)
            XCTAssertEqual(ghostty.applies(in: context), ghosttyApplies, name)
            XCTAssertEqual(tmux.applies(in: context), tmuxApplies, name)
        }
    }

    func testTmuxAdapterClickCommandIncludesQuotedExecutableTokenAndGhosttyFallback() throws {
        let growlrrr = try makeExecutable(named: "growlrrr", in: tempDir)
        let sock = try makeUnixSocket()
        let panes = [
            paneRow(session: "$0", window: "@1"),
            paneRow(session: "$1", window: "@1"),
        ]
        let clients = [clientRow(tty: "/dev/ttys003", pid: 34567, created: 500, session: "$1")]
        let runner = FakeRunner { call in
            if call.arguments.contains("list-panes") { return self.data(panes) }
            if call.arguments.contains("list-clients") { return self.data(clients) }
            return nil
        }
        let env = baseEnvironment(hint: "1", extra: [
            "TMUX": "\(sock),\(serverPid),1",
            "GHOSTTY_RESOURCES_DIR": "/opt/ghostty",
        ])
        let context = makeContext(
            environment: env, growlrrrExecutable: growlrrr, runner: runner)

        let command = try XCTUnwrap(TmuxAdapter().clickCommand(in: context))
        let origin = try XCTUnwrap(TmuxOrigin.capture(
            in: makeContext(environment: env, runner: FakeRunner { call in
                if call.arguments.contains("list-panes") { return self.data(panes) }
                return self.data(clients)
            }), validateSocket: { _ in true }))
        let token = try XCTUnwrap(origin.encodedToken())

        XCTAssertEqual(
            TmuxOrigin.decode(token: token)?.preferredSessionId, "$1")
        XCTAssertTrue(command.contains("( '\(growlrrr.path)' __reactivate-tmux '\(token)'"), command)
        XCTAssertTrue(command.contains("case \"$status\" in"), command)
        XCTAssertTrue(command.contains("0) : ;;"), command)
        XCTAssertTrue(command.contains("10) /usr/bin/open -b com.mitchellh.ghostty ;;"), command)
        XCTAssertTrue(command.contains("*) /usr/bin/open -b com.mitchellh.ghostty ;;"), command)
        XCTAssertTrue(command.hasSuffix(")"), command)

        // 发送阶段只有 tmux 查询，不调用 osascript/switch/focus。
        for call in runner.calls {
            XCTAssertFalse(call.executable.contains("osascript"))
            XCTAssertFalse(call.arguments.contains("switch-client"))
        }
    }

    func testTmuxAdapterFallbackUsesParentAppWhenNoGhosttyHint() throws {
        let growlrrr = try makeExecutable(named: "growlrrr", in: tempDir)
        let parent = URL(fileURLWithPath: "/Applications/Parent 'App'.app")
        let runner = FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data([self.paneRow(session: "$0")])
            }
            return Data()
        }
        let sock = try makeUnixSocket()
        let env: [String: String] = [
            "TERM_PROGRAM": "tmux",
            "TMUX": "\(sock),\(serverPid),0",
            "TMUX_PANE": "%12",
            "PATH": binDir.path,
        ]
        let context = makeContext(
            environment: env, parentApp: parent, growlrrrExecutable: growlrrr, runner: runner)

        let command = try XCTUnwrap(TmuxAdapter().clickCommand(in: context))
        XCTAssertTrue(
            command.contains("*) open -a '/Applications/Parent '\\''App'\\''.app' ;;"), command)
        XCTAssertFalse(command.contains("*) /usr/bin/open -b com.mitchellh.ghostty ;;"), command)
    }

    func testTmuxAdapterFallbackIsNoOpWithoutGhosttyHintOrParentApp() throws {
        let growlrrr = try makeExecutable(named: "growlrrr", in: tempDir)
        let runner = FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data([self.paneRow(session: "$0")])
            }
            return Data()
        }
        let sock = try makeUnixSocket()
        let env: [String: String] = [
            "TERM_PROGRAM": "tmux",
            "TMUX": "\(sock),\(serverPid),0",
            "TMUX_PANE": "%12",
            "PATH": binDir.path,
        ]
        let context = makeContext(environment: env, growlrrrExecutable: growlrrr, runner: runner)

        let command = try XCTUnwrap(TmuxAdapter().clickCommand(in: context))
        XCTAssertTrue(command.contains("*) : ;;"), command)
    }

    func testTmuxAdapterReturnsFallbackWhenExecutableOrCaptureIsMissing() throws {
        let growlrrr = try makeExecutable(named: "growlrrr", in: tempDir)
        let nonExecutable = tempDir.appendingPathComponent("plain")
        try Data().write(to: nonExecutable)
        let runner = FakeRunner { _ in nil }

        let sock = try makeUnixSocket()

        // ghostty hint → open -b fallback even when capture fails
        let envHint = baseEnvironment(extra: [
            "TMUX": "\(sock),\(serverPid),0",
            "GHOSTTY_RESOURCES_DIR": "/opt/ghostty",
        ])
        let ctxHint = makeContext(environment: envHint, runner: runner)
        XCTAssertEqual(
            TmuxAdapter().clickCommand(in: ctxHint),
            "/usr/bin/open -b com.mitchellh.ghostty")

        // no hint, no parent, no executable → nil
        let envPlain: [String: String] = [
            "TERM_PROGRAM": "tmux",
            "TMUX": "\(sock),\(serverPid),0",
            "TMUX_PANE": "%12",
            "PATH": binDir.path,
        ]
        let ctxPlain = makeContext(environment: envPlain, runner: runner)
        XCTAssertNil(TmuxAdapter().clickCommand(in: ctxPlain))

        // capture works but executable is nil / not executable → fallback
        let goodRunner = FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data([self.paneRow(session: "$0")])
            }
            return Data()
        }
        let ctxNilExe = makeContext(environment: envPlain, runner: goodRunner)
        XCTAssertNil(TmuxAdapter().clickCommand(in: ctxNilExe))
        let ctxBadExe = makeContext(
            environment: envPlain, growlrrrExecutable: nonExecutable, runner: goodRunner)
        XCTAssertNil(TmuxAdapter().clickCommand(in: ctxBadExe))
        XCTAssertNotNil(growlrrr.path)

        // malformed env (only one marker) still applies but falls back safely
        var envBroken = envPlain
        envBroken["TMUX_PANE"] = nil
        envBroken["TMUX"] = nil
        envBroken["TMUX_PANE"] = "%12"
        let ctxBroken = makeContext(environment: envBroken, runner: goodRunner)
        XCTAssertTrue(TmuxAdapter().applies(in: ctxBroken))
        XCTAssertNil(TmuxAdapter().clickCommand(in: ctxBroken))
    }

    func testTmuxAdapterDoesNotEmbedRawSocketPathInClickCommand() throws {
        let growlrrr = try makeExecutable(named: "growlrrr", in: tempDir)
        let evilSocket = try makeUnixSocket(
            path: "/tmp/grrr evil'; touch pwned-\(UUID().uuidString.prefix(8))")
        let env: [String: String] = [
            "TERM_PROGRAM": "tmux",
            "TMUX": "\(evilSocket),\(serverPid),0",
            "TMUX_PANE": "%12",
            "PATH": binDir.path,
            "GHOSTTY_RESOURCES_DIR": "/opt/ghostty",
        ]
        let runner = FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data([self.paneRow(session: "$0")])
            }
            return Data()
        }
        let context = makeContext(
            environment: env, growlrrrExecutable: growlrrr, runner: runner)
        let command = try XCTUnwrap(TmuxAdapter().clickCommand(in: context))
        XCTAssertFalse(command.contains("pwned"), command)
        XCTAssertFalse(command.contains(evilSocket), command)

        // 载荷本身应保留原 socket 路径
        let range = try XCTUnwrap(command.range(of: "'([A-Za-z0-9+/=]+)'", options: .regularExpression))
        let token = String(command[range]).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        XCTAssertEqual(TmuxOrigin.decode(token: token)?.socketPath, evilSocket)
    }

    func testTmuxAdapterShellQuotesExecutablePathWithSingleQuote() throws {
        let weirdDir = tempDir.appendingPathComponent("we'ird")
        try FileManager.default.createDirectory(at: weirdDir, withIntermediateDirectories: true)
        let growlrrr = try makeExecutable(named: "growlrrr", in: weirdDir)
        let runner = FakeRunner { call in
            if call.arguments.contains("list-panes") {
                return self.data([self.paneRow(session: "$0")])
            }
            return Data()
        }
        let context = makeContext(
            environment: baseEnvironment(extra: [
                "TMUX": "\(try makeUnixSocket()),\(serverPid),0",
                "GHOSTTY_RESOURCES_DIR": "/opt/ghostty",
            ]),
            growlrrrExecutable: growlrrr,
            runner: runner)
        let command = try XCTUnwrap(TmuxAdapter().clickCommand(in: context))
        let quoted = AdapterContext.shellQuoted(growlrrr.path)
        XCTAssertTrue(quoted.contains("'\\''"), quoted)
        XCTAssertTrue(command.contains("( \(quoted) __reactivate-tmux '"), command)
    }
}
