import AppKit
import Darwin
import Foundation

public struct GhosttyTerminal: Equatable {
    public let uuid: String
    public let tty: String

    public init(uuid: String, tty: String) {
        self.uuid = uuid
        self.tty = tty
    }
}

/// Reads Ghostty's terminals and focuses one by its UUID + TTY.
///
/// The AppleScript sources are fixed and never interpolate external input;
/// targets are passed as `run argv` arguments.
public enum GhosttyFocus {
    public typealias Runner =
        (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) -> CommandResult

    public static let bundleIdentifier = "com.mitchellh.ghostty"
    static let osascriptPath = "/usr/bin/osascript"

    public static let enumerateScript = """
        tell application "Ghostty"
            set rows to {}
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with s in terminals of t
                        try
                            set sid to (id of s as text)
                            set stty to (tty of s as text)
                            if sid is not "missing value" and stty is not "missing value" then
                                set end of rows to (sid & "|" & stty)
                            end if
                        end try
                    end repeat
                end repeat
            end repeat
        end tell
        set AppleScript's text item delimiters to linefeed
        return rows as text
        """

    public static let focusScript = """
        on run argv
            set targetID to item 1 of argv
            set targetTTY to item 2 of argv
            tell application "Ghostty"
                set targetWindowID to ""
                set matchCount to 0
                repeat with w in windows
                    set wid to id of w as text
                    repeat with t in tabs of w
                        repeat with s in terminals of t
                            try
                                if (id of s as text) is targetID and (tty of s as text) is targetTTY then
                                    set matchCount to matchCount + 1
                                    set targetWindowID to wid
                                end if
                            end try
                        end repeat
                    end repeat
                end repeat
                if matchCount is not 1 then
                    return "error:matches=" & matchCount
                end if
                try
                    set targetTerminal to terminal id targetID
                    if (tty of targetTerminal as text) is not targetTTY then
                        return "error:changed"
                    end if
                    focus targetTerminal
                on error
                    return "error:focus"
                end try
                set frontMatched to false
                repeat with i from 1 to 10
                    try
                        if (id of front window as text) is targetWindowID then
                            set frontMatched to true
                            exit repeat
                        end if
                    end try
                    delay 0.1
                end repeat
                if not frontMatched then
                    return "error:not-front"
                end if
                try
                    set selTab to selected tab of (window id targetWindowID)
                    set ft to focused terminal of selTab
                    if (id of ft as text) is not targetID or (tty of ft as text) is not targetTTY then
                        return "error:not-focused"
                    end if
                    return "ok|" & (id of ft as text) & "|" & (tty of ft as text)
                on error
                    return "error:not-focused"
                end try
            end tell
        end run
        """

    public static let liveRunner: Runner = { executable, arguments, timeout in
        BoundedCommand.run(executable: executable, arguments: arguments, timeout: timeout)
    }

    public static func isGhosttyRunning() -> Bool {
        if NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == bundleIdentifier
        }) {
            return true
        }
        // When growlrrr is invoked from a background terminal session,
        // NSWorkspace cannot see GUI apps belonging to the Aqua session.
        // Fall back to a same-user process check so we still never launch
        // Ghostty just to probe for it.
        return isGhosttyProcessRunningForCurrentUser()
    }

    private static func isGhosttyProcessRunningForCurrentUser() -> Bool {
        guard
            let appURL = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: bundleIdentifier)
        else { return false }
        let executableURL =
            Bundle(url: appURL)?.executableURL
            ?? appURL.appendingPathComponent("Contents/MacOS/ghostty")
        let expectedPath = executableURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard !expectedPath.isEmpty else { return false }

        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return false }

        let uid = getuid()
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        for index in 0..<Int(filled) {
            let pid = pids[index]
            guard pid > 0 else { continue }
            let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard length > 0 else { continue }
            let path = URL(fileURLWithPath: String(cString: pathBuffer))
                .resolvingSymlinksInPath().standardizedFileURL.path
            guard path == expectedPath else { continue }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) > 0 else { continue }
            if info.pbi_uid == uid { return true }
        }
        return false
    }

    public static func parseTerminals(_ output: String) -> [GhosttyTerminal] {
        var parsed: [GhosttyTerminal] = []
        for line in output.components(separatedBy: .newlines) where !line.isEmpty {
            let fields = line.components(separatedBy: "|")
            guard fields.count == 2 else { continue }
            guard let canonical = UUID(uuidString: fields[0])?.uuidString else { continue }
            let tty = fields[1]
            guard TmuxValidation.isValidTTY(tty) else { continue }
            parsed.append(GhosttyTerminal(uuid: canonical, tty: tty))
        }
        return sanitized(parsed)
    }

    /// Validates rows, canonicalizes UUIDs, removes duplicate pairs, and drops
    /// any mapping where one UUID has two TTys or one TTY has two UUIDs.
    static func sanitized(_ terminals: [GhosttyTerminal]) -> [GhosttyTerminal] {
        var valid: [GhosttyTerminal] = []
        var seen = Set<String>()
        for terminal in terminals {
            guard let canonical = UUID(uuidString: terminal.uuid)?.uuidString,
                TmuxValidation.isValidTTY(terminal.tty)
            else { continue }
            let key = canonical + "|" + terminal.tty
            if seen.insert(key).inserted {
                valid.append(GhosttyTerminal(uuid: canonical, tty: terminal.tty))
            }
        }

        var ttysByUUID: [String: Set<String>] = [:]
        var uuidsByTTY: [String: Set<String>] = [:]
        for terminal in valid {
            ttysByUUID[terminal.uuid, default: []].insert(terminal.tty)
            uuidsByTTY[terminal.tty, default: []].insert(terminal.uuid)
        }
        return valid.filter { terminal in
            ttysByUUID[terminal.uuid]?.count == 1 && uuidsByTTY[terminal.tty]?.count == 1
        }
    }

    /// Returns nil when the script failed; returns [] when Ghostty is not
    /// running (never launching it to probe).
    public static func enumerate(
        isRunning: () -> Bool = isGhosttyRunning,
        using runner: Runner = liveRunner,
        timeout: TimeInterval = 1.5
    ) -> [GhosttyTerminal]? {
        guard isRunning() else { return [] }
        let result = runner(osascriptPath, ["-e", enumerateScript], timeout)
        guard result.succeeded else { return nil }
        return parseTerminals(String(decoding: result.stdout, as: UTF8.self))
    }

    public static func focus(
        uuid: String,
        tty: String,
        isRunning: () -> Bool = isGhosttyRunning,
        using runner: Runner = liveRunner,
        timeout: TimeInterval = 1.5
    ) -> Bool {
        guard let canonical = UUID(uuidString: uuid)?.uuidString,
            TmuxValidation.isValidTTY(tty)
        else { return false }
        guard isRunning() else { return false }

        let result = runner(osascriptPath, ["-e", focusScript, "--", canonical, tty], timeout)
        guard result.succeeded else { return false }
        let output = String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = output.components(separatedBy: "|")
        guard parts.count == 3, parts[0] == "ok",
            UUID(uuidString: parts[1])?.uuidString == canonical,
            parts[2] == tty
        else { return false }
        return true
    }
}
