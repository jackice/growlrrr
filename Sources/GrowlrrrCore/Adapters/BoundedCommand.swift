import Darwin
import Foundation

public struct CommandResult: Equatable {
    /// Exit status, or -1 when the process could not be launched.
    public let status: Int32
    public let stdout: Data
    public let stderr: Data
    public let timedOut: Bool
    public let outputOverflow: Bool

    public init(
        status: Int32 = -1,
        stdout: Data = Data(),
        stderr: Data = Data(),
        timedOut: Bool = false,
        outputOverflow: Bool = false
    ) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.outputOverflow = outputOverflow
    }

    public var succeeded: Bool {
        !timedOut && !outputOverflow && status == 0
    }
}

/// Runs a subprocess with a wall-clock deadline and bounded output.
///
/// stdout and stderr are drained concurrently with non-blocking reads and a
/// poll loop, so readers always exit even when a grandchild keeps a pipe open.
/// On timeout or overflow the child is terminated (SIGTERM, then SIGKILL after
/// a short grace) and reaped; signals are only sent while it is still running.
public enum BoundedCommand {
    private struct ReadResult {
        let data: Data
        let overflow: Bool
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stdout = Data()
        private var stderr = Data()
        private var overflow = false
        private var stop = false

        func setStdout(_ result: ReadResult) {
            lock.lock()
            stdout = result.data
            if result.overflow { overflow = true }
            lock.unlock()
        }

        func setStderr(_ result: ReadResult) {
            lock.lock()
            stderr = result.data
            if result.overflow { overflow = true }
            lock.unlock()
        }

        func markOverflow() {
            lock.lock()
            overflow = true
            lock.unlock()
        }

        var hasOverflow: Bool {
            lock.lock()
            defer { lock.unlock() }
            return overflow
        }

        var shouldStop: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stop
        }

        func requestStop() {
            lock.lock()
            stop = true
            lock.unlock()
        }

        var result: (stdout: Data, stderr: Data, overflow: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (stdout, stderr, overflow)
        }
    }

    public static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval? = nil,
        stdoutLimit: Int = 1 << 20,
        stderrLimit: Int = 8 << 10
    ) -> CommandResult {
        let stdoutLimit = max(0, stdoutLimit)
        let stderrLimit = max(0, stderrLimit)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        do {
            try process.run()
        } catch {
            return CommandResult(
                status: -1, stdout: Data(), stderr: Data(), timedOut: false, outputOverflow: false)
        }

        // The parent must close its copies of the write ends, otherwise the
        // readers never see EOF when the child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        setNonBlocking(outPipe.fileHandleForReading.fileDescriptor)
        setNonBlocking(errPipe.fileHandleForReading.fileDescriptor)

        let box = OutputBox()
        let reading = DispatchGroup()
        reading.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = readPipe(
                fileHandle: outPipe.fileHandleForReading, limit: stdoutLimit, box: box)
            box.setStdout(result)
            reading.leave()
        }
        reading.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = readPipe(
                fileHandle: errPipe.fileHandleForReading, limit: stderrLimit, box: box)
            box.setStderr(result)
            reading.leave()
        }

        let start = ProcessInfo.processInfo.systemUptime
        let deadline = timeout.map { start + max(0, $0) }
        var timedOut = false
        var terminationStartedAt: TimeInterval?
        var killed = false

        while true {
            if exitSemaphore.wait(timeout: .now() + 0.01) == .success {
                break
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let deadline, now >= deadline, !timedOut {
                timedOut = true
            }
            if box.hasOverflow || timedOut {
                // Never signal a process that may already have exited and
                // been reaped; its PID could have been reused.
                guard process.isRunning else { continue }
                if terminationStartedAt == nil {
                    process.terminate()
                    terminationStartedAt = now
                } else if !killed, now - (terminationStartedAt ?? now) >= 0.2 {
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                    killed = true
                }
            }
        }
        process.waitUntilExit()

        // Give the readers a short bounded window to consume EOF. If a
        // grandchild still holds a pipe open, stop them; their poll loop wakes
        // within 50ms and exits.
        let drainLimit: TimeInterval
        if let timeout {
            let remaining = max(0, (start + timeout) - ProcessInfo.processInfo.systemUptime)
            drainLimit = min(remaining + 0.1, 0.5)
        } else {
            drainLimit = 0.5
        }
        var drainIncomplete = false
        if reading.wait(timeout: .now() + drainLimit) == .timedOut {
            drainIncomplete = true
            box.requestStop()
            _ = reading.wait(timeout: .now() + 0.5)
        }

        let output = box.result
        return CommandResult(
            status: process.terminationStatus,
            stdout: output.stdout,
            stderr: output.stderr,
            timedOut: timedOut,
            outputOverflow: output.overflow || drainIncomplete)
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func readPipe(
        fileHandle: FileHandle, limit: Int, box: OutputBox
    ) -> ReadResult {
        let fd = fileHandle.fileDescriptor
        var data = Data()
        var overflow = false
        var buffer = [UInt8](repeating: 0, count: 65_536)
        defer { try? fileHandle.close() }

        readLoop: while true {
            if box.shouldStop { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollResult = poll(&descriptor, 1, 50)
            if pollResult < 0 {
                if errno == EINTR { continue }
                break
            }
            if pollResult == 0 { continue }
            if (descriptor.revents & Int16(POLLNVAL)) != 0 { break }

            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, raw.count)
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            if count == 0 { break }

            let chunk = Data(buffer[0..<count])
            let remaining = limit - data.count
            if chunk.count > remaining {
                if remaining > 0 {
                    data.append(chunk.prefix(remaining))
                }
                overflow = true
                box.markOverflow()
                break readLoop
            }
            data.append(chunk)
        }
        return ReadResult(data: data, overflow: overflow)
    }
}
