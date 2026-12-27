import Foundation

struct CommandResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data
}

protocol CommandRunning: Sendable {
    func run(_ path: String, _ arguments: [String], timeout: Double) async throws -> CommandResult
}

/// Runs a program on a background queue and kills it when it takes too long.
struct SystemCommandRunner: CommandRunning {
    func run(_ path: String, _ arguments: [String], timeout: Double) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try Self.runBlocking(path, arguments, timeout: timeout) })
            }
        }
    }

    private static func runBlocking(_ path: String, _ arguments: [String], timeout: Double) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()

        // Read while it runs: a large library does not fit in a pipe, and the program would wait forever
        let output = Collected(), errors = Collected()
        let reading = DispatchGroup()
        for (pipe, target) in [(stdout, output), (stderr, errors)] {
            let handle = pipe.fileHandleForReading
            // Own threads, so a full thread pool cannot keep the pipes from being emptied
            reading.enter()
            Thread.detachNewThread {
                target.set((try? handle.readToEnd()) ?? Data())
                reading.leave()
            }
        }

        let deadline = DispatchTime.now() + timeout
        if ended.wait(timeout: deadline) == .timedOut {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            ended.wait()
            throw LibraryReadError.timedOut(seconds: timeout)
        }
        // Normally at once; a leftover child could still hold the pipe open
        guard reading.wait(timeout: max(deadline, .now() + 5)) == .success else {
            throw LibraryReadError.timedOut(seconds: timeout)
        }
        return CommandResult(status: process.terminationStatus, stdout: output.value, stderr: errors.value)
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        var value: Data { lock.withLock { data } }
        func set(_ new: Data) { lock.withLock { data = new } }
    }
}
