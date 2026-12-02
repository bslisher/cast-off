import Darwin
import Foundation

struct SubprocessResult: Equatable {
    let status: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
    let cancelled: Bool
    let outputIncomplete: Bool
    let launchError: String?

    var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }

    var combinedOutput: String {
        let out = stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty { return err }
        if err.isEmpty { return out }
        return out + "\n" + err
    }
}

private final class LockedDataBox {
    private let lock = NSLock()
    private var storage = Data()

    func store(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    func load() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Runs an external helper command with separate stdout/stderr pipes read concurrently,
/// synchronized buffer ownership, a monotonic timeout, and cooperative cancellation.
func runSubprocess(
    _ executable: String,
    _ arguments: [String],
    timeout: TimeInterval = 15.0,
    isCancelled: () -> Bool = { false }
) -> SubprocessResult {
    if isCancelled() {
        return SubprocessResult(
            status: -1, stdout: Data(), stderr: Data(),
            timedOut: false, cancelled: true, outputIncomplete: false, launchError: nil
        )
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    process.standardInput = FileHandle.nullDevice

    // Install termination observation BEFORE launch.
    let exitSemaphore = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in
        exitSemaphore.signal()
    }

    do {
        try process.run()
    } catch {
        return SubprocessResult(
            status: -1, stdout: Data(), stderr: Data(),
            timedOut: false, cancelled: false, outputIncomplete: false, launchError: error.localizedDescription
        )
    }

    // Close parent write ends immediately so EOF arrives as soon as the child exits.
    try? stdoutPipe.fileHandleForWriting.close()
    try? stderrPipe.fileHandleForWriting.close()

    let readGroup = DispatchGroup()
    let outBox = LockedDataBox()
    let errBox = LockedDataBox()

    readGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        outBox.store(data)
        readGroup.leave()
    }

    readGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        errBox.store(data)
        readGroup.leave()
    }

    let start = ProcessInfo.processInfo.systemUptime
    var timedOut = false
    var cancelled = false

    while true {
        if exitSemaphore.wait(timeout: .now() + .milliseconds(50)) == .success {
            break
        }
        if isCancelled() {
            cancelled = true
            terminateSubprocess(process)
            _ = exitSemaphore.wait(timeout: .now() + .seconds(2))
            break
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        if elapsed >= timeout {
            timedOut = true
            terminateSubprocess(process)
            _ = exitSemaphore.wait(timeout: .now() + .seconds(2))
            break
        }
    }

    let drainResult = readGroup.wait(timeout: .now() + .seconds(2))
    let outputIncomplete = (drainResult == .timedOut)
    if outputIncomplete {
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
    }

    let status: Int32 = process.isRunning ? -1 : process.terminationStatus
    return SubprocessResult(
        status: status,
        stdout: outBox.load(),
        stderr: errBox.load(),
        timedOut: timedOut,
        cancelled: cancelled,
        outputIncomplete: outputIncomplete,
        launchError: nil
    )
}

private func terminateSubprocess(_ process: Process) {
    let pid = process.processIdentifier
    guard pid > 0, process.isRunning else { return }
    _ = kill(pid, SIGTERM)
    let deadline = ProcessInfo.processInfo.systemUptime + 0.5
    while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
        usleep(25_000)
    }
    if process.isRunning {
        _ = kill(pid, SIGKILL)
    }
}
