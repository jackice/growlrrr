import Foundation

public typealias TmuxCommandRunner =
    (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) -> CommandResult

public enum TmuxReactivationReason: String, Error, Equatable {
    case invalidPayload
    case binaryUnavailable
    case socketUnavailable
    case queryFailed
    case serverChanged
    case paneGone
    case paneChanged
    case ambiguousSession
    case noViewer
    case ambiguousViewer
    case scriptUnavailable
    case timeout
    case switchFailed
    case postCheckFailed
    case focusFailed
    case changedDuringCheck
}

public enum TmuxReactivationResult: Equatable {
    case exact
    case unavailable(TmuxReactivationReason)
    case partial(TmuxReactivationReason)
}

public struct TmuxReactivationOutcome: Equatable {
    public let result: TmuxReactivationResult
    public let hasGhosttyEvidence: Bool

    public init(result: TmuxReactivationResult, hasGhosttyEvidence: Bool) {
        self.result = result
        self.hasGhosttyEvidence = hasGhosttyEvidence
    }

    public var exitCode: Int32 {
        switch result {
        case .exact: return 0
        case .unavailable, .partial: return hasGhosttyEvidence ? 10 : 11
        }
    }

    public var diagnostic: String {
        switch result {
        case .exact: return "exact"
        case .unavailable(let reason): return "unavailable(\(reason.rawValue))"
        case .partial(let reason): return "partial(\(reason.rawValue))"
        }
    }
}

public struct TmuxViewer: Equatable {
    public let client: TmuxClientRecord
    public let terminal: GhosttyTerminal

    public init(client: TmuxClientRecord, terminal: GhosttyTerminal) {
        self.client = client
        self.terminal = terminal
    }
}

public enum TmuxViewerSelection: Equatable {
    case selected(TmuxViewer)
    case noViewer
    case ambiguousViewer
}

/// Pure mapping and selection rules between tmux clients and Ghostty
/// terminals. Only interactive clients whose TTY maps 1:1 to a terminal are
/// candidates.
public enum TmuxViewerSelector {
    public static func viewers(
        clients: [TmuxClientRecord], terminals: [GhosttyTerminal]
    ) -> [TmuxViewer] {
        let cleanTerminals = GhosttyFocus.sanitized(terminals)
        let interactive = clients.filter { $0.isInteractive }
        var countsByTTY: [String: Int] = [:]
        for client in interactive {
            countsByTTY[client.tty, default: 0] += 1
        }
        let terminalByTTY = Dictionary(
            uniqueKeysWithValues: cleanTerminals.map { ($0.tty, $0) })
        return interactive.compactMap { client in
            guard countsByTTY[client.tty] == 1, let terminal = terminalByTTY[client.tty] else {
                return nil
            }
            return TmuxViewer(client: client, terminal: terminal)
        }
    }

    public static func select(
        targetSessionId: String,
        preferredClient: TmuxPreferredClient?,
        clients: [TmuxClientRecord],
        terminals: [GhosttyTerminal]
    ) -> TmuxViewerSelection {
        let all = viewers(clients: clients, terminals: terminals)

        func matchesPreferred(_ viewer: TmuxViewer) -> Bool {
            guard let preferred = preferredClient else { return false }
            return viewer.client.tty == preferred.tty && viewer.client.pid == preferred.pid
                && viewer.client.created == preferred.created
        }

        let onTarget = all.filter { $0.client.sessionId == targetSessionId }
        if onTarget.count == 1 { return .selected(onTarget[0]) }
        if onTarget.count > 1 {
            if let match = onTarget.first(where: matchesPreferred) { return .selected(match) }
            return .ambiguousViewer
        }
        if all.count == 1 { return .selected(all[0]) }
        if all.count > 1 {
            if let match = all.first(where: matchesPreferred) { return .selected(match) }
            return .ambiguousViewer
        }
        return .noViewer
    }
}

public enum TmuxReactivation {
    public static let liveTmuxRunner: TmuxCommandRunner = { executable, arguments, timeout in
        BoundedCommand.run(executable: executable, arguments: arguments, timeout: timeout)
    }

    static let ghosttyOpenCommand = "/usr/bin/open -b com.mitchellh.ghostty"
    static let postCheckFormat =
        "#{client_tty}|#{client_pid}|#{client_created}|#{session_id}|#{window_id}|#{pane_id}|#{client_control_mode}|#{client_readonly}"

    public static func originFallback(in context: AdapterContext) -> String? {
        if TmuxOrigin.ghosttyHint(environment: context.environment) {
            return ghosttyOpenCommand
        }
        if let parentApp = context.parentApp {
            return "open -a \(AdapterContext.shellQuoted(parentApp.path))"
        }
        return nil
    }

    public static func clickCommand(
        executable: URL, origin: TmuxOrigin, fallback: String?
    ) -> String? {
        guard let token = origin.encodedToken() else { return fallback }
        let quotedExecutable = AdapterContext.shellQuoted(executable.path)
        let quotedToken = AdapterContext.shellQuoted(token)
        let fallbackCommand = fallback ?? ":"
        return """
            ( \(quotedExecutable) __reactivate-tmux \(quotedToken)
              status=$?
              case "$status" in
                0) : ;;
                10) \(ghosttyOpenCommand) ;;
                *) \(fallbackCommand) ;;
              esac
            )
            """
    }

    // MARK: - Coordinates

    private struct ResolvedTarget {
        let sessionId: String
        let windowId: String
        let paneId: String
    }

    private struct ClientPosition {
        let client: TmuxClientRecord
        let windowId: String
        let paneId: String
    }

    public static func run(
        origin: TmuxOrigin,
        tmuxRunner: @escaping TmuxCommandRunner = liveTmuxRunner,
        ghosttyIsRunning: @escaping () -> Bool = GhosttyFocus.isGhosttyRunning,
        ghosttyRunner: @escaping GhosttyFocus.Runner = GhosttyFocus.liveRunner,
        totalBudget: TimeInterval = 5.0
    ) -> TmuxReactivationOutcome {
        let started = ProcessInfo.processInfo.systemUptime
        func remaining() -> TimeInterval {
            max(0, totalBudget - (ProcessInfo.processInfo.systemUptime - started))
        }
        func unavailable(
            _ reason: TmuxReactivationReason, evidence: Bool
        ) -> TmuxReactivationOutcome {
            TmuxReactivationOutcome(result: .unavailable(reason), hasGhosttyEvidence: evidence)
        }
        func partial(_ reason: TmuxReactivationReason) -> TmuxReactivationOutcome {
            TmuxReactivationOutcome(result: .partial(reason), hasGhosttyEvidence: true)
        }
        func tmuxTimeout(_ cap: TimeInterval) -> TimeInterval? {
            let now = remaining()
            guard now > 0 else { return nil }
            return min(cap, now)
        }

        let tmuxQueryTimeout: TimeInterval = 1.0
        let switchTimeout: TimeInterval = 1.0
        let ghosttyTimeout: TimeInterval = 1.5

        guard origin.validate() else {
            return unavailable(.invalidPayload, evidence: origin.ghosttyHint)
        }
        guard tmuxTimeout(tmuxQueryTimeout) != nil else {
            return unavailable(.timeout, evidence: origin.ghosttyHint)
        }
        guard TmuxOrigin.validateTmuxExecutable(origin.tmuxExecutable) else {
            return unavailable(.binaryUnavailable, evidence: origin.ghosttyHint)
        }
        guard TmuxOrigin.isValidLocalSocket(origin.socketPath) else {
            return unavailable(.socketUnavailable, evidence: origin.ghosttyHint)
        }

        func runTmux(_ arguments: [String], timeout: TimeInterval) -> CommandResult {
            tmuxRunner(origin.tmuxExecutable, arguments, timeout)
        }

        func queryPanes() -> Result<[TmuxPaneRecord], TmuxReactivationReason> {
            guard let timeout = tmuxTimeout(tmuxQueryTimeout) else { return .failure(.timeout) }
            let arguments = [
                "-N", "-S", origin.socketPath, "list-panes", "-a", "-F", TmuxOrigin.paneFormat,
            ]
            let result = runTmux(arguments, timeout: timeout)
            if result.timedOut { return .failure(.timeout) }
            guard result.succeeded, let rows = TmuxPaneRecord.parse(result.stdout) else {
                return .failure(.queryFailed)
            }
            return .success(rows)
        }

        func queryClients() -> Result<[TmuxClientRecord], TmuxReactivationReason> {
            guard let timeout = tmuxTimeout(tmuxQueryTimeout) else { return .failure(.timeout) }
            let arguments = [
                "-N", "-S", origin.socketPath, "list-clients", "-F", TmuxOrigin.clientFormat,
            ]
            let result = runTmux(arguments, timeout: timeout)
            if result.timedOut { return .failure(.timeout) }
            guard result.succeeded, let rows = TmuxClientRecord.parse(result.stdout) else {
                return .failure(.queryFailed)
            }
            return .success(rows)
        }

        func enumerateTerminals() -> Result<[GhosttyTerminal], TmuxReactivationReason> {
            guard let timeout = tmuxTimeout(ghosttyTimeout) else { return .failure(.timeout) }
            guard
                let terminals = GhosttyFocus.enumerate(
                    isRunning: ghosttyIsRunning, using: ghosttyRunner, timeout: timeout)
            else { return .failure(.scriptUnavailable) }
            return .success(terminals)
        }

        // Initial read-only phase.
        let panes: [TmuxPaneRecord]
        switch queryPanes() {
        case .success(let value): panes = value
        case .failure(let reason): return unavailable(reason, evidence: origin.ghosttyHint)
        }

        let target: ResolvedTarget
        switch resolveTarget(origin: origin, panes: panes) {
        case .success(let value): target = value
        case .failure(let reason): return unavailable(reason, evidence: origin.ghosttyHint)
        }

        let clients: [TmuxClientRecord]
        switch queryClients() {
        case .success(let value): clients = value
        case .failure(let reason): return unavailable(reason, evidence: origin.ghosttyHint)
        }
        guard clients.contains(where: { $0.isInteractive }) else {
            return unavailable(.noViewer, evidence: origin.ghosttyHint)
        }

        let terminals: [GhosttyTerminal]
        switch enumerateTerminals() {
        case .success(let value): terminals = value
        case .failure(let reason): return unavailable(reason, evidence: origin.ghosttyHint)
        }

        let candidateViewers = TmuxViewerSelector.viewers(clients: clients, terminals: terminals)
        let evidence = origin.ghosttyHint || !candidateViewers.isEmpty

        let viewer: TmuxViewer
        switch TmuxViewerSelector.select(
            targetSessionId: target.sessionId,
            preferredClient: origin.preferredClient,
            clients: clients,
            terminals: terminals)
        {
        case .selected(let value): viewer = value
        case .noViewer: return unavailable(.noViewer, evidence: evidence)
        case .ambiguousViewer: return unavailable(.ambiguousViewer, evidence: evidence)
        }

        // Re-verify everything read-only immediately before the mutation.
        guard tmuxTimeout(tmuxQueryTimeout) != nil else {
            return unavailable(.timeout, evidence: evidence)
        }
        guard TmuxOrigin.validateTmuxExecutable(origin.tmuxExecutable) else {
            return unavailable(.binaryUnavailable, evidence: evidence)
        }
        guard TmuxOrigin.isValidLocalSocket(origin.socketPath) else {
            return unavailable(.socketUnavailable, evidence: evidence)
        }

        let reverifiedPanes: [TmuxPaneRecord]
        switch queryPanes() {
        case .success(let value): reverifiedPanes = value
        case .failure(let reason): return unavailable(reason, evidence: evidence)
        }
        let reverifiedTarget: ResolvedTarget
        switch resolveTarget(origin: origin, panes: reverifiedPanes) {
        case .success(let value): reverifiedTarget = value
        case .failure(let reason): return unavailable(reason, evidence: evidence)
        }
        guard reverifiedTarget.sessionId == target.sessionId,
            reverifiedTarget.windowId == target.windowId,
            reverifiedTarget.paneId == origin.paneId
        else { return unavailable(.changedDuringCheck, evidence: evidence) }

        let reverifiedClients: [TmuxClientRecord]
        switch queryClients() {
        case .success(let value): reverifiedClients = value
        case .failure(let reason): return unavailable(reason, evidence: evidence)
        }
        let matchingClients = reverifiedClients.filter {
            $0.isInteractive && $0.tty == viewer.client.tty && $0.pid == viewer.client.pid
                && $0.created == viewer.client.created
                && $0.sessionId == viewer.client.sessionId
        }
        guard matchingClients.count == 1 else {
            return unavailable(.changedDuringCheck, evidence: evidence)
        }
        let selectedClient = matchingClients[0]

        let reverifiedTerminals: [GhosttyTerminal]
        switch enumerateTerminals() {
        case .success(let value): reverifiedTerminals = value
        case .failure(let reason): return unavailable(reason, evidence: evidence)
        }
        let matchingTerminals = GhosttyFocus.sanitized(reverifiedTerminals).filter {
            $0.uuid == viewer.terminal.uuid && $0.tty == viewer.terminal.tty
        }
        guard matchingTerminals.count == 1 else {
            return unavailable(.changedDuringCheck, evidence: evidence)
        }

        // Switch only the selected client to the fully qualified target.
        guard let switchBudget = tmuxTimeout(switchTimeout) else {
            return unavailable(.timeout, evidence: evidence)
        }
        let fullyQualifiedTarget =
            "\(target.sessionId):\(target.windowId).\(origin.paneId)"
        let switchArguments = [
            "-N", "-S", origin.socketPath, "switch-client", "-E", "-c", selectedClient.tty, "-t",
            fullyQualifiedTarget,
        ]
        let switchResult = runTmux(switchArguments, timeout: switchBudget)
        if switchResult.timedOut || !switchResult.succeeded {
            return partial(.switchFailed)
        }

        // Post-check with the explicit client.
        guard let postTimeout = tmuxTimeout(tmuxQueryTimeout) else {
            return partial(.postCheckFailed)
        }
        let postArguments = [
            "-N", "-S", origin.socketPath, "list-clients", "-F", postCheckFormat,
        ]
        let postResult = runTmux(postArguments, timeout: postTimeout)
        guard !postResult.timedOut, postResult.succeeded,
            let positions = parsePostCheck(postResult.stdout)
        else { return partial(.postCheckFailed) }
        let matchingPositions = positions.filter {
            $0.client.tty == selectedClient.tty && $0.client.pid == selectedClient.pid
                && $0.client.created == selectedClient.created
        }
        guard matchingPositions.count == 1 else { return partial(.postCheckFailed) }
        let position = matchingPositions[0]
        guard position.client.isInteractive,
            position.client.sessionId == target.sessionId,
            position.windowId == target.windowId,
            position.paneId == origin.paneId
        else { return partial(.postCheckFailed) }

        // Focus the Ghostty terminal.
        guard let focusTimeout = tmuxTimeout(ghosttyTimeout) else {
            return partial(.focusFailed)
        }
        let focused = GhosttyFocus.focus(
            uuid: viewer.terminal.uuid,
            tty: viewer.terminal.tty,
            isRunning: ghosttyIsRunning,
            using: ghosttyRunner,
            timeout: focusTimeout)
        guard focused else { return partial(.focusFailed) }

        return TmuxReactivationOutcome(result: .exact, hasGhosttyEvidence: true)
    }

    // MARK: - Parsing helpers

    private static func resolveTarget(
        origin: TmuxOrigin, panes: [TmuxPaneRecord]
    ) -> Result<ResolvedTarget, TmuxReactivationReason> {
        guard let first = panes.first else { return .failure(.paneGone) }
        guard first.serverPid == origin.serverPid,
            first.startTime == origin.serverStartTime,
            first.uid == origin.serverUid
        else { return .failure(.serverChanged) }

        let rows = panes.filter { $0.paneId == origin.paneId }
        guard let target = rows.first else { return .failure(.paneGone) }
        guard target.panePid == origin.panePid, !target.paneDead,
            TmuxValidation.isValidTTY(target.paneTty)
        else { return .failure(.paneChanged) }

        var sessions: [String] = []
        for row in rows {
            guard row.serverPid == target.serverPid,
                row.startTime == target.startTime,
                row.uid == target.uid,
                row.windowId == target.windowId,
                row.panePid == target.panePid,
                row.paneDead == target.paneDead,
                row.paneTty == target.paneTty
            else { return .failure(.paneChanged) }
            if !sessions.contains(row.sessionId) {
                sessions.append(row.sessionId)
            }
        }

        let session: String
        if let preferred = origin.preferredSessionId, sessions.contains(preferred) {
            session = preferred
        } else if sessions.count == 1 {
            session = sessions[0]
        } else {
            return .failure(.ambiguousSession)
        }

        return .success(
            ResolvedTarget(sessionId: session, windowId: target.windowId, paneId: target.paneId))
    }

    private static func parsePostCheck(_ data: Data) -> [ClientPosition]? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        if text.isEmpty { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var positions: [ClientPosition] = []
        for line in lines {
            guard !line.isEmpty else { return nil }
            let fields = line.components(separatedBy: "|")
            guard fields.count == 8 else { return nil }
            let tty = fields[0]
            let controlMode = fields[6] == "1"
            let readonly = fields[7] == "1"
            guard fields[6] == "0" || fields[6] == "1",
                fields[7] == "0" || fields[7] == "1"
            else { return nil }
            // Control/read-only clients may have no TTY; they still must not
            // make the whole post-check output unparsable.
            if controlMode || readonly {
                guard tty.isEmpty || TmuxValidation.isValidTTY(tty) else { return nil }
            } else {
                guard TmuxValidation.isValidTTY(tty) else { return nil }
            }
            guard let pid = strictInt(fields[1], maxDigits: 10), pid > 0,
                let created = strictInt(fields[2], maxDigits: 15), created >= 0,
                TmuxValidation.isValidSessionId(fields[3]),
                TmuxValidation.isValidWindowId(fields[4]),
                TmuxValidation.isValidPaneId(fields[5])
            else { return nil }
            let client = TmuxClientRecord(
                tty: tty,
                pid: pid,
                created: created,
                sessionId: fields[3],
                controlMode: controlMode,
                readonly: readonly)
            positions.append(
                ClientPosition(client: client, windowId: fields[4], paneId: fields[5]))
        }
        return positions
    }
}

/// Hidden CLI entry used by the click-time shell command.
public enum TmuxReactivateEntry {
    public static func run(
        arguments: [String],
        tmuxRunner: @escaping TmuxCommandRunner = TmuxReactivation.liveTmuxRunner,
        ghosttyIsRunning: @escaping () -> Bool = GhosttyFocus.isGhosttyRunning,
        ghosttyRunner: @escaping GhosttyFocus.Runner = GhosttyFocus.liveRunner,
        totalBudget: TimeInterval = 5.0,
        errorOutput: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }
    ) -> Int32 {
        guard arguments.count == 1 else {
            errorOutput("tmux-reactivate: invalid arguments\n")
            return 2
        }
        guard let origin = TmuxOrigin.decode(token: arguments[0]) else {
            errorOutput("tmux-reactivate: invalid payload\n")
            return 11
        }
        let outcome = TmuxReactivation.run(
            origin: origin,
            tmuxRunner: tmuxRunner,
            ghosttyIsRunning: ghosttyIsRunning,
            ghosttyRunner: ghosttyRunner,
            totalBudget: totalBudget)
        errorOutput("tmux-reactivate: \(outcome.diagnostic)\n")
        return outcome.exitCode
    }
}
