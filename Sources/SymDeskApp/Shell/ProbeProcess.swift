import Darwin
import Foundation
import SymairaCLIRunner

/// Runs one `symbrain` command for the detection probe and guarantees that
/// the process, and anything it started, is gone when the probe is cancelled
/// or runs out of time: SIGTERM to the whole process group, SIGKILL after a
/// short grace period, and the child is reaped (no zombie).
///
// ponytail: `SymairaCLIRunner` (CoreKit 0.23.0) only sends SIGTERM to the child
// and then waits for it, so a `symbrain` that ignores SIGTERM keeps running and its
// task never ends. This is a thin stand-in for the two bounded status commands
// (`version`, `doctor`); the rest of the app keeps using `CLIRunner`. Delete it for
// `CLIRunner` once CoreKit escalates SIGTERM to SIGKILL on cancellation (gap text:
// docs/one-app/screens.md, "Known gaps"; not filed yet).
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

    /// `run` for a command that prints one JSON document: the document decoded
    /// with snake_case keys, or the `CLIRunnerError` the rest of the app already
    /// understands.
    static func runDecoding<T: Decodable>(
        _ type: T.Type, executable: URL, arguments: [String]
    ) async throws -> T {
        let output = try await run(
            executable: executable, arguments: arguments,
            environment: CLIRunner.augmentedEnvironment(ProcessInfo.processInfo.environment))
        guard !output.truncated else { throw CLIRunnerError.outputTruncated(size: defaultMaxOutputBytes) }
        guard output.status == 0 else {
            throw CLIRunnerError.executionFailed(
                code: output.status,
                fullStderr: String(decoding: output.stderr, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(T.self, from: output.stdout)
        } catch {
            throw CLIRunnerError.invalidJSON(description: String(describing: error))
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
            // `pipe()` is not atomic with close-on-exec: another spawn in the app
            // that does not use CLOEXEC_DEFAULT must not inherit these ends and
            // keep a pipe open. The child's own copies come from `dup2`, which
            // clears the flag on the target.
            for fd in outPipe + errPipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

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
                    // Wait for the leader without reaping it: while it is a zombie its pid,
                    // and so the group id, cannot be reused. Then, under the lock that
                    // `signalGroup` takes, remove what is left of the group, reap, and only
                    // then mark it reaped, so a late SIGKILL can never reach a recycled pid.
                    var info = siginfo_t()
                    while waitid(P_PID, id_t(self.pid), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
                    var status: Int32 = 0
                    self.lock.lock()
                    killpg(self.pid, SIGKILL)
                    while waitpid(self.pid, &status, 0) < 0 && errno == EINTR {}
                    // One SIGKILL can miss a member that a dying shell was forking at
                    // that moment: the new child holds the output pipes, so the drains
                    // never see EOF. While any member is left, the group id cannot be
                    // reused, so repeat until the group is empty (ESRCH), bounded.
                    var sweeps = 0
                    while killpg(self.pid, SIGKILL) == 0 && sweeps < 200 {
                        sweeps += 1
                        usleep(10_000)
                    }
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

// MARK: - Bounded run

extension ProbeProcess {
    struct TimedOut: Error {}

    /// Runs `operation` with a hard bound that does not depend on the
    /// operation honouring cancellation: whichever finishes first resumes the
    /// caller. The timeout, and a cancellation of the caller, also cancel the
    /// operation, so a process it owns can be terminated at once.
    nonisolated static func bounded<T: Sendable>(
        timeout: Duration, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = ResumeOnce<T>()
        let work = Task {
            do { gate.resume(.success(try await operation())) } catch { gate.resume(.failure(error)) }
        }
        let timer = Task {
            // A cancelled timer must not fall through to the timeout.
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            if gate.resume(.failure(TimedOut())) { work.cancel() }
        }
        return try await withTaskCancellationHandler {
            defer { timer.cancel() }
            return try await withCheckedThrowingContinuation { gate.install($0) }
        } onCancel: {
            _ = gate.resume(.failure(CancellationError()))
            work.cancel()
            timer.cancel()
        }
    }
}

/// Delivers one result to one continuation, from whichever task gets there
/// first; a result that arrives before the continuation is installed waits for it.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private enum State {
        case waiting
        case installed(CheckedContinuation<T, Error>)
        case done(Result<T, Error>?)
    }

    private let lock = NSLock()
    private var state = State.waiting

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if case .done(let result) = state {
            lock.unlock()
            if let result { continuation.resume(with: result) }
            return
        }
        state = .installed(continuation)
        lock.unlock()
    }

    /// Returns true if this call delivered the result.
    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        switch state {
        case .waiting:
            state = .done(result)
            lock.unlock()
            return true
        case .installed(let continuation):
            state = .done(nil)
            lock.unlock()
            continuation.resume(with: result)
            return true
        case .done:
            lock.unlock()
            return false
        }
    }
}
