import Foundation

public struct TmuxPreferredClient: Codable, Equatable {
    public let tty: String
    public let pid: Int
    public let created: Int

    public init(tty: String, pid: Int, created: Int) {
        self.tty = tty
        self.pid = pid
        self.created = created
    }
}

public struct TmuxEnvironment: Equatable {
    public let socketPath: String
    public let serverPid: Int
    /// Normalized like `$0`, when TMUX carried a valid session hint.
    public let sessionHint: String?
    public let paneId: String

    public init(socketPath: String, serverPid: Int, sessionHint: String?, paneId: String) {
        self.socketPath = socketPath
        self.serverPid = serverPid
        self.sessionHint = sessionHint
        self.paneId = paneId
    }
}

public struct TmuxPaneRecord: Equatable {
    public let serverPid: Int
    public let startTime: Int
    public let uid: Int
    public let sessionId: String
    public let windowId: String
    public let paneId: String
    public let panePid: Int
    public let paneDead: Bool
    public let paneTty: String

    public init(
        serverPid: Int,
        startTime: Int,
        uid: Int,
        sessionId: String,
        windowId: String,
        paneId: String,
        panePid: Int,
        paneDead: Bool,
        paneTty: String
    ) {
        self.serverPid = serverPid
        self.startTime = startTime
        self.uid = uid
        self.sessionId = sessionId
        self.windowId = windowId
        self.paneId = paneId
        self.panePid = panePid
        self.paneDead = paneDead
        self.paneTty = paneTty
    }

    public static func parse(_ data: Data) -> [TmuxPaneRecord]? {
        guard let lines = splitLines(data) else { return nil }
        var records: [TmuxPaneRecord] = []
        for line in lines {
            guard !line.isEmpty else { return nil }
            let fields = line.components(separatedBy: "|")
            guard fields.count == 9 else { return nil }
            let isDead = fields[7] == "1"
            guard isDead || fields[7] == "0" else { return nil }
            guard let pid = strictInt(fields[0], maxDigits: 10), pid > 0,
                let start = strictInt(fields[1], maxDigits: 15), start >= 0,
                let uid = strictInt(fields[2], maxDigits: 10), uid >= 0,
                TmuxValidation.isValidSessionId(fields[3]),
                TmuxValidation.isValidWindowId(fields[4]),
                TmuxValidation.isValidPaneId(fields[5])
            else { return nil }
            // tmux prints an empty pane_pid for dead panes kept by remain-on-exit.
            let panePid: Int
            if isDead && fields[6].isEmpty {
                panePid = 0
            } else {
                guard let parsed = strictInt(fields[6], maxDigits: 10), parsed > 0 else {
                    return nil
                }
                panePid = parsed
            }
            let tty = fields[8]
            guard tty.isEmpty || TmuxValidation.isValidTTY(tty) else { return nil }
            records.append(
                TmuxPaneRecord(
                    serverPid: pid,
                    startTime: start,
                    uid: uid,
                    sessionId: fields[3],
                    windowId: fields[4],
                    paneId: fields[5],
                    panePid: panePid,
                    paneDead: isDead,
                    paneTty: tty))
        }
        return records
    }
}

public struct TmuxClientRecord: Equatable {
    public let tty: String
    public let pid: Int
    public let created: Int
    public let sessionId: String
    public let controlMode: Bool
    public let readonly: Bool

    public init(
        tty: String,
        pid: Int,
        created: Int,
        sessionId: String,
        controlMode: Bool,
        readonly: Bool
    ) {
        self.tty = tty
        self.pid = pid
        self.created = created
        self.sessionId = sessionId
        self.controlMode = controlMode
        self.readonly = readonly
    }

    public var isInteractive: Bool {
        !controlMode && !readonly && TmuxValidation.isValidTTY(tty)
    }

    public static func parse(_ data: Data) -> [TmuxClientRecord]? {
        guard let lines = splitLines(data) else { return nil }
        var records: [TmuxClientRecord] = []
        for line in lines {
            guard !line.isEmpty else { return nil }
            let fields = line.components(separatedBy: "|")
            guard fields.count == 6 else { return nil }
            let tty = fields[0]
            let controlMode = fields[4] == "1"
            let readonly = fields[5] == "1"
            guard fields[4] == "0" || fields[4] == "1",
                fields[5] == "0" || fields[5] == "1"
            else { return nil }
            // Control/read-only clients may have no TTY at all.
            if controlMode || readonly {
                guard tty.isEmpty || TmuxValidation.isValidTTY(tty) else { return nil }
            } else {
                guard TmuxValidation.isValidTTY(tty) else { return nil }
            }
            guard let pid = strictInt(fields[1], maxDigits: 10), pid > 0,
                let created = strictInt(fields[2], maxDigits: 15), created >= 0,
                TmuxValidation.isValidSessionId(fields[3])
            else { return nil }
            records.append(
                TmuxClientRecord(
                    tty: tty,
                    pid: pid,
                    created: created,
                    sessionId: fields[3],
                    controlMode: controlMode,
                    readonly: readonly))
        }
        return records
    }
}

public struct TmuxOrigin: Codable, Equatable {
    public static let currentVersion = 1
    static let maxJSONBytes = 8 * 1024
    static let maxBase64Chars = 10_924
    static let paneFormat =
        "#{pid}|#{start_time}|#{uid}|#{session_id}|#{window_id}|#{pane_id}|#{pane_pid}|#{pane_dead}|#{pane_tty}"
    static let clientFormat =
        "#{client_tty}|#{client_pid}|#{client_created}|#{session_id}|#{client_control_mode}|#{client_readonly}"

    public let version: Int
    public let tmuxExecutable: String
    public let socketPath: String
    public let serverPid: Int
    public let serverStartTime: Int
    public let serverUid: Int
    public let paneId: String
    public let panePid: Int
    public let preferredSessionId: String?
    public let capturedWindowId: String?
    public let ghosttyHint: Bool
    public let preferredClient: TmuxPreferredClient?

    public init(
        version: Int = TmuxOrigin.currentVersion,
        tmuxExecutable: String,
        socketPath: String,
        serverPid: Int,
        serverStartTime: Int,
        serverUid: Int,
        paneId: String,
        panePid: Int,
        preferredSessionId: String? = nil,
        capturedWindowId: String? = nil,
        ghosttyHint: Bool = false,
        preferredClient: TmuxPreferredClient? = nil
    ) {
        self.version = version
        self.tmuxExecutable = tmuxExecutable
        self.socketPath = socketPath
        self.serverPid = serverPid
        self.serverStartTime = serverStartTime
        self.serverUid = serverUid
        self.paneId = paneId
        self.panePid = panePid
        self.preferredSessionId = preferredSessionId
        self.capturedWindowId = capturedWindowId
        self.ghosttyHint = ghosttyHint
        self.preferredClient = preferredClient
    }

    // MARK: - Environment

    public static func isCandidate(environment: [String: String]) -> Bool {
        let termProgram = environment["TERM_PROGRAM"] ?? ""
        let hasMarker =
            !(environment["TMUX"] ?? "").isEmpty || !(environment["TMUX_PANE"] ?? "").isEmpty
        switch termProgram {
        case "ghostty", "tmux", "":
            return hasMarker
        default:
            return false
        }
    }

    public static func ghosttyHint(environment: [String: String]) -> Bool {
        environment["TERM_PROGRAM"] == "ghostty"
            || !(environment["GHOSTTY_RESOURCES_DIR"] ?? "").isEmpty
    }

    public static func parseEnvironment(_ environment: [String: String]) -> TmuxEnvironment? {
        guard let tmux = environment["TMUX"], !tmux.isEmpty,
            let pane = environment["TMUX_PANE"], TmuxValidation.isValidPaneId(pane)
        else { return nil }

        guard let lastComma = tmux.lastIndex(of: ",") else { return nil }
        let beforeLast = tmux[..<lastComma]
        guard let previousComma = beforeLast.lastIndex(of: ",") else { return nil }
        let socket = String(tmux[..<previousComma])
        let pidPart = String(beforeLast[beforeLast.index(after: previousComma)...])
        let hintPart = String(tmux[tmux.index(after: lastComma)...])

        guard TmuxValidation.isSafeAbsolutePath(socket),
            let pid = strictInt(pidPart, maxDigits: 10), pid > 0, pid <= Int(Int32.max)
        else { return nil }

        var hint: String?
        if let value = strictInt(hintPart, maxDigits: 9), value >= 0 {
            hint = "$\(value)"
        }

        return TmuxEnvironment(
            socketPath: socket, serverPid: pid, sessionHint: hint, paneId: pane)
    }

    // MARK: - Executable and socket checks

    public static func findTmuxExecutable(environment: [String: String]) -> String? {
        guard let path = environment["PATH"], !path.isEmpty else { return nil }
        for component in path.split(separator: ":", omittingEmptySubsequences: false) {
            let rawDir = String(component)
            guard rawDir.hasPrefix("/") else { continue }
            var dir = rawDir
            while dir.count > 1 && dir.hasSuffix("/") {
                dir.removeLast()
            }
            let candidate = (dir == "/" ? "" : dir) + "/tmux"
            var info = stat()
            guard lstat(candidate, &info) == 0 else { continue }
            guard validateTmuxExecutable(candidate) else { continue }
            return candidate
        }
        return nil
    }

    public static func validateTmuxExecutable(_ path: String) -> Bool {
        guard TmuxValidation.isSafeAbsolutePath(path), path.utf8.count <= 4096,
            (path as NSString).lastPathComponent == "tmux"
        else { return false }

        var linkInfo = stat()
        guard lstat(path, &linkInfo) == 0 else { return false }

        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        guard (resolved as NSString).lastPathComponent == "tmux" else { return false }

        var info = stat()
        guard stat(resolved, &info) == 0 else { return false }
        guard (info.st_mode & 0o170000) == 0o100000 else { return false }  // regular file
        guard (info.st_mode & 0o111) != 0 else { return false }  // executable
        guard info.st_uid == geteuid() || info.st_uid == 0 else { return false }
        guard (info.st_mode & 0o022) == 0 else { return false }  // not group/other writable
        return true
    }

    public static func isValidLocalSocket(_ path: String) -> Bool {
        guard TmuxValidation.isSafeAbsolutePath(path) else { return false }
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        guard (info.st_mode & 0o170000) == 0o140000 else { return false }  // socket
        guard info.st_uid == getuid() else { return false }
        return true
    }

    // MARK: - Capture

    public static func capture(
        in context: AdapterContext,
        validateSocket: @escaping (String) -> Bool = TmuxOrigin.isValidLocalSocket,
        queryTimeout: TimeInterval = 0.75,
        totalBudget: TimeInterval = 2.0
    ) -> TmuxOrigin? {
        let started = ProcessInfo.processInfo.systemUptime
        func remaining() -> TimeInterval {
            max(0, totalBudget - (ProcessInfo.processInfo.systemUptime - started))
        }

        let environment = context.environment
        guard let env = parseEnvironment(environment) else { return nil }
        guard validateSocket(env.socketPath) else { return nil }
        guard let tmux = findTmuxExecutable(environment: environment) else { return nil }

        let paneTimeout = min(queryTimeout, remaining())
        guard paneTimeout > 0 else { return nil }
        let paneArgs = ["-N", "-S", env.socketPath, "list-panes", "-a", "-F", paneFormat]
        guard let paneData = context.run(tmux, paneArgs, timeout: paneTimeout),
            let rows = TmuxPaneRecord.parse(paneData)
        else { return nil }

        let targetRows = rows.filter { $0.paneId == env.paneId }
        guard let first = targetRows.first else { return nil }
        let currentUid = Int(getuid())
        guard first.serverPid == env.serverPid,
            first.uid == currentUid,
            !first.paneDead,
            first.panePid > 0,
            TmuxValidation.isValidTTY(first.paneTty)
        else { return nil }

        var sessions: [String] = []
        for row in targetRows {
            guard row.serverPid == first.serverPid,
                row.startTime == first.startTime,
                row.uid == first.uid,
                row.windowId == first.windowId,
                row.panePid == first.panePid,
                row.paneDead == first.paneDead,
                row.paneTty == first.paneTty
            else { return nil }
            if !sessions.contains(row.sessionId) {
                sessions.append(row.sessionId)
            }
        }

        let preferredSession: String?
        if let hint = env.sessionHint, sessions.contains(hint) {
            preferredSession = hint
        } else if sessions.count == 1 {
            preferredSession = sessions[0]
        } else {
            preferredSession = nil
        }

        var preferredClient: TmuxPreferredClient?
        if let preferredSession, remaining() > 0 {
            let clientTimeout = min(queryTimeout, remaining())
            let clientArgs = [
                "-N", "-S", env.socketPath, "list-clients", "-F", clientFormat,
            ]
            if clientTimeout > 0,
                let clientData = context.run(tmux, clientArgs, timeout: clientTimeout),
                let clients = TmuxClientRecord.parse(clientData)
            {
                let interactive = clients.filter {
                    $0.isInteractive && $0.sessionId == preferredSession
                }
                if interactive.count == 1 {
                    let client = interactive[0]
                    preferredClient = TmuxPreferredClient(
                        tty: client.tty, pid: client.pid, created: client.created)
                }
            }
        }

        let origin = TmuxOrigin(
            version: currentVersion,
            tmuxExecutable: tmux,
            socketPath: env.socketPath,
            serverPid: first.serverPid,
            serverStartTime: first.startTime,
            serverUid: first.uid,
            paneId: first.paneId,
            panePid: first.panePid,
            preferredSessionId: preferredSession,
            capturedWindowId: first.windowId,
            ghosttyHint: ghosttyHint(environment: environment),
            preferredClient: preferredClient)
        return origin.validate() ? origin : nil
    }

    // MARK: - Payload

    public func validate() -> Bool {
        guard version == Self.currentVersion else { return false }
        guard TmuxValidation.isSafeAbsolutePath(tmuxExecutable),
            tmuxExecutable.utf8.count <= 4096,
            (tmuxExecutable as NSString).lastPathComponent == "tmux"
        else { return false }
        guard TmuxValidation.isSafeAbsolutePath(socketPath), socketPath.utf8.count <= 4096 else {
            return false
        }
        guard serverPid > 0, serverPid <= Int(Int32.max) else { return false }
        guard serverStartTime >= 0, serverStartTime <= 9_000_000_000_000_000 else { return false }
        guard serverUid >= 0, serverUid <= Int(UInt32.max) else { return false }
        guard TmuxValidation.isValidPaneId(paneId) else { return false }
        guard panePid > 0, panePid <= Int(Int32.max) else { return false }
        if let preferredSessionId, !TmuxValidation.isValidSessionId(preferredSessionId) {
            return false
        }
        if let capturedWindowId, !TmuxValidation.isValidWindowId(capturedWindowId) {
            return false
        }
        if let preferredClient {
            guard TmuxValidation.isValidTTY(preferredClient.tty),
                preferredClient.pid > 0, preferredClient.pid <= Int(Int32.max),
                preferredClient.created >= 0,
                preferredClient.created <= 9_000_000_000_000_000
            else { return false }
        }
        return true
    }

    public func encodedToken() -> String? {
        guard validate() else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), data.count <= Self.maxJSONBytes else {
            return nil
        }
        return data.base64EncodedString()
    }

    public static func decode(token: String) -> TmuxOrigin? {
        guard !token.isEmpty, token.utf8.count <= maxBase64Chars else { return nil }
        for byte in token.utf8 {
            let isUpper = byte >= 65 && byte <= 90
            let isLower = byte >= 97 && byte <= 122
            let isDigit = byte >= 48 && byte <= 57
            let isSymbol = byte == 43 || byte == 47 || byte == 61  // + / =
            guard isUpper || isLower || isDigit || isSymbol else { return nil }
        }
        guard let data = Data(base64Encoded: token), data.count <= maxJSONBytes else {
            return nil
        }
        guard let origin = try? JSONDecoder().decode(TmuxOrigin.self, from: data),
            origin.validate()
        else { return nil }
        return origin
    }
}

// MARK: - Shared validation

enum TmuxValidation {
    static func isSafeAbsolutePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 4096 else { return false }
        for byte in path.utf8 where byte < 0x20 || byte == 0x7f {
            return false
        }
        return true
    }

    static func isValidTTY(_ tty: String) -> Bool {
        guard tty.hasPrefix("/dev/"), tty.utf8.count <= 128 else { return false }
        let name = tty.dropFirst(5)
        guard !name.isEmpty else { return false }
        return name.utf8.allSatisfy { byte in
            (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
                || byte == 46 || byte == 95 || byte == 45
        }
    }

    static func isValidSessionId(_ value: String) -> Bool { isPrefixedNumber(value, prefix: 36) }  // $
    static func isValidWindowId(_ value: String) -> Bool { isPrefixedNumber(value, prefix: 64) }  // @
    static func isValidPaneId(_ value: String) -> Bool { isPrefixedNumber(value, prefix: 37) }  // %

    private static func isPrefixedNumber(_ value: String, prefix: UInt8) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 2, bytes.count <= 10, bytes[0] == prefix else { return false }
        let digits = bytes.dropFirst()
        if digits.count > 1 && digits.first == 48 { return false }
        return digits.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}

private func splitLines(_ data: Data) -> [String]? {
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    if text.isEmpty { return [] }
    var lines = text.components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    return lines
}

func strictInt(_ value: String, maxDigits: Int) -> Int? {
    let bytes = Array(value.utf8)
    guard !bytes.isEmpty, bytes.count <= maxDigits else { return nil }
    guard bytes.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
    return Int(value)
}
