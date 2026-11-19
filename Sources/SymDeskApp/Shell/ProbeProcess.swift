import Darwin
import Foundation

/// Runs one `symbrain` command for the detection probe and guarantees that
/// the process, and anything it started, is gone when the probe is cancelled
/// or runs out of time: SIGTERM to the whole process group, SIGKILL after a
/// short grace period, and the child is reaped (no zombie).
///
/// ponytail: `SymairaCLIRunner` (CoreKit 0.23.0) only sends SIGTERM to the
/// child and then waits for it, so a `symbrain` that ignores SIGTERM keeps
/// running and its task never ends. This is a thin, single-purpose stand-in
/// for the probe only: it is not a general process runner and the rest of the
/// app keeps using `CLIRunner`. Drop it for `CLIRunner` as soon as CoreKit
/// adds kill escalation to its cancellation handler.
enum ProbeProcess {
    struct Output: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data
        /// Output hit `maxOutputBytes`; the process was killed.
        let truncated: Bool
    }

    struct SpawnFailure: Error, Equatable {
        /// `errno` of the failed `posix_spawn`.
        let code: Int32
    }

    /// How long a cancelled process gets to exit on SIGTERM before SIGKILL.
    static let defaultGrace: Duration = .seconds(2)
    static let defaultMaxOutputBytes = 4 * 1024 * 1024

    /// Runs `executable` and returns when it has exited and its output is
    /// complete. Cancelling the calling task terminates the process (SIGTERM,
    /// then SIGKILL after `grace`) and throws `CancellationError`.
    static func run(
        executable: URL, arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        maxOutputBytes: Int = defaultMaxOutputBytes, grace: Duration = defaultGrace
    ) async throws -> Output {
        try Task.checkCancellation()
        let child = try Child.spawn(executable: executable.path, arguments: arguments, environment: environment)
        return try await withTaskCancellationHandler {
            let truncated = Flag()
            async let out = drain(child.stdoutFD, limit: maxOutputBytes, child: child, truncated: truncated)
            async let err = drain(child.stderrFD, limit: maxOutputBytes, child: child, truncated: truncated)
            let status = await child.wait()
            let stdout = await out
            let stderr = await err
            try Task.checkCancellation()
            return Output(status: status, stdout: stdout, stderr: stderr, truncated: truncated.value)
        } onCancel: {
            child.terminateThenKill(after: grace)
        }
    }

    // MARK: - Reading

    private static func drain(_ fd: Int32, limit: Int, child: Child, truncated: Flag) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = read(fd, &buffer, buffer.count)
                    if count < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if count == 0 { break }
                    if data.count + count > limit {
                        data.append(contentsOf: buffer[0..<(limit - data.count)])
                        truncated.set()
                        child.signalGroup(SIGKILL)
                        break
                    }
                    data.append(contentsOf: buffer[0..<count])
                }
                close(fd)
                continuation.resume(returning: data)
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        func set() {
            lock.lock()
            stored = true
            lock.unlock()
        }
    }

    // MARK: - The child

    /// A spawned process in its own process group (group id == pid).
    final class Child: @unchecked Sendable {
        let pid: pid_t
        let stdoutFD: Int32
        let stderrFD: Int32
        private let lock = NSLock()
        private var reaped = false

        private init(pid: pid_t, stdoutFD: Int32, stderrFD: Int32) {
            self.pid = pid
            self.stdoutFD = stdoutFD
            self.stderrFD = stderrFD
        }

        static func spawn(executable: String, arguments: [String], environment: [String: String]) throws -> Child {
            var outPipe: [Int32] = [0, 0]
            var errPipe: [Int32] = [0, 0]
            guard pipe(&outPipe) == 0 else { throw SpawnFailure(code: errno) }
            guard pipe(&errPipe) == 0 else {
                let code = errno
                close(outPipe[0])
                close(outPipe[1])
                throw SpawnFailure(code: code)
            }

            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
            posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            // Own process group, so one signal reaches every descendant; and no
            // inherited descriptors other than the three above.
            // The child starts with default signal dispositions and an empty
            // signal mask, whatever this process has set (a blocked or ignored
            // SIGTERM would be inherited and make the first signal useless).
            var defaultSignals = sigset_t()
            sigfillset(&defaultSignals)
            var emptyMask = sigset_t()
            sigemptyset(&emptyMask)
            posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
            posix_spawnattr_setsigmask(&attributes, &emptyMask)
            posix_spawnattr_setflags(
                &attributes,
                Int16(
                    POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
                        | POSIX_SPAWN_SETSIGMASK))
            posix_spawnattr_setpgroup(&attributes, 0)

            let argv = ([executable] + arguments).map { strdup($0) } + [nil]
            let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                argv.forEach { free($0) }
                envp.forEach { free($0) }
            }

            var pid: pid_t = 0
            let result = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            close(outPipe[1])
            close(errPipe[1])
            guard result == 0 else {
                close(outPipe[0])
                close(errPipe[0])
                throw SpawnFailure(code: result)
            }
            return Child(pid: pid, stdoutFD: outPipe[0], stderrFD: errPipe[0])
        }

        /// Waits for the leader, reaps it, then removes whatever is left of
        /// its group, so nothing outlives the probe and no pipe stays open.
        func wait() async -> Int32 {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var status: Int32 = 0
                    while waitpid(self.pid, &status, 0) < 0 && errno == EINTR {}
                    killpg(self.pid, SIGKILL)
                    self.lock.lock()
                    self.reaped = true
                    self.lock.unlock()
                    let code: Int32
                    if (status & 0x7f) == 0 {
                        code = (status >> 8) & 0xff
                    } else {
                        code = 128 + (status & 0x7f)
                    }
                    continuation.resume(returning: code)
                }
            }
        }

        /// A signal for the group, unless the leader is already reaped (its
        /// pid may be reused by then).
        func signalGroup(_ signal: Int32) {
            lock.lock()
            defer { lock.unlock() }
            if !reaped { killpg(pid, signal) }
        }

        func terminateThenKill(after grace: Duration) {
            signalGroup(SIGTERM)
            let seconds = Double(grace.components.seconds) + Double(grace.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
                signalGroup(SIGKILL)
            }
        }
    }
}
