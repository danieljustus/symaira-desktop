#if os(macOS)
import Darwin
import Dispatch
import Foundation
import os
import SymairaCLIRunner

/// Owns the suspended process and the unnamed status channel. Only this runner
/// may wait for/reap its PID; neither validation nor a SIGCHLD handler may reap
/// it. An unreaped child retains its PID, even if it has already exited.
enum VaultSuspendedLaunch {
    // Blocking Security calls never occupy the Swift cooperative pool. If one
    // hangs, queue no further Security work behind it that can run after expiry.
    private static let validationQueue = DispatchQueue(label: "com.symaira.vault.status-validation")
    private static let pollInterval: Duration = .milliseconds(5)

    enum Event: Sendable {
        case channelsReady(stdout: Int32, stderr: Int32)
        case environmentReady([String])
        case spawned(pid_t)
        case signalled(pid_t, Int32)
        case reaped(pid_t, Int32)
    }

    static func run(
        path: String,
        arguments: [String],
        timeout: Double,
        maxOutputBytes: Int,
        parentEnvironment: [String: String] = [:],
        observe: @escaping @Sendable (Event) -> Void = { _ in },
        validate: @escaping @Sendable (pid_t) -> Bool
    ) async throws -> CLIResult {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0 else { throw CLIRunnerError.timeout(seconds: timeout) }
        let deadline = ContinuousClock.now + .seconds(timeout)
        let spawn = Phase<Result<Child, VaultBindingError>>()
        defer { if case .success(let child)? = spawn.abandon() { child.discard(observe: observe) } }
        let child = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result<Child, VaultBindingError> { () throws(VaultBindingError) -> Child in
                    try Child.spawn(path: path, arguments: arguments, parentEnvironment: parentEnvironment, observe: observe) {
                        spawn.isPending && ContinuousClock.now < deadline
                    }
                }
                // If a blocked spawn returns after the caller left, its worker
                // still owns and reaps the late child.
                if !spawn.publish(outcome), case .success(let child) = outcome {
                    child.discard(observe: observe)
                }
            }
            return try await awaitPhase(spawn, deadline: deadline, timeout: timeout).get()
        } onCancel: {
            spawn.cancel()
        }
        var ownsPID = true
        defer {
            if ownsPID { child.killAndReap(observe: observe) }
            child.closePipes()
        }

        try checkBudget(deadline, timeout: timeout)
        let validation = Phase<Bool>()
        defer { _ = validation.abandon() }
        validationQueue.async {
            guard validation.isPending, ContinuousClock.now < deadline else { return }
            _ = validation.publish(validate(child.pid))
        }
        let approved = try await awaitPhase(validation, deadline: deadline, timeout: timeout)
        guard approved else { throw VaultBindingError.bindingRejected }
        try checkBudget(deadline, timeout: timeout)
        guard kill(child.pid, SIGCONT) == 0 else { throw VaultBindingError.spawnFailed(errno) }
        observe(.signalled(child.pid, SIGCONT))

        // The parent never reads on rejection. After resume, advance both
        // nonblocking pipes each round, including after their buffers reach cap.
        var out = Capture(descriptor: child.stdout, cap: max(0, maxOutputBytes))
        var err = Capture(descriptor: child.stderr, cap: max(0, maxOutputBytes))
        var scratch = [UInt8](repeating: 0, count: 16 * 1024)
        var status: Int32 = 0
        while true {
            try checkBudget(deadline, timeout: timeout)
            let outProgress = try out.drain(&scratch)
            let errProgress = try err.drain(&scratch)
            if out.eof, err.eof {
                let waited = waitpid(child.pid, &status, WNOHANG)
                if waited == child.pid {
                    ownsPID = false
                    observe(.reaped(child.pid, status))
                    break
                }
                if waited < 0, errno != EINTR {
                    let code = errno
                    // If a future caller violates exclusive reaping, never
                    // signal a PID that the kernel says is not our child.
                    if code == ECHILD { ownsPID = false }
                    throw VaultBindingError.spawnFailed(code)
                }
            }
            if !outProgress, !errProgress { try await Task.sleep(for: pollInterval) }
        }
        try checkBudget(deadline, timeout: timeout)
        let signal = status & 0x7f
        return CLIResult(
            stdout: out.data, stderr: err.data,
            exitCode: signal == 0 ? (status >> 8) & 0xff : signal,
            isTruncated: out.truncated || err.truncated
        )
    }

    private static func checkBudget(_ deadline: ContinuousClock.Instant, timeout: Double) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw CLIRunnerError.timeout(seconds: timeout) }
    }

    private static func awaitPhase<Value: Sendable>(
        _ phase: Phase<Value>, deadline: ContinuousClock.Instant, timeout: Double
    ) async throws -> Value {
        while true {
            try checkBudget(deadline, timeout: timeout)
            if let value = phase.take() { return value }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// Handoff rather than a structured task race: an uninterruptible worker
    /// may finish late, but the caller does not join it to report a timeout.
    private final class Phase<Value: Sendable>: Sendable {
        private struct State: Sendable {
            var pending = true
            var value: Value?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        var isPending: Bool { state.withLock { $0.pending } }

        func publish(_ value: Value) -> Bool {
            state.withLock {
                guard $0.pending else { return false }
                $0.value = value
                return true
            }
        }

        func take() -> Value? {
            state.withLock {
                guard $0.pending, let value = $0.value else { return nil }
                $0 = State(pending: false)
                return value
            }
        }

        func cancel() { state.withLock { $0.pending = false } }

        func abandon() -> Value? {
            state.withLock {
                let value = $0.value
                $0 = State(pending: false)
                return value
            }
        }
    }

    private struct Child: Sendable {
        let pid: pid_t
        let stdout: Int32
        let stderr: Int32

        static func spawn(
            path: String, arguments: [String], parentEnvironment: [String: String],
            observe: @Sendable (Event) -> Void, maySpawn: () -> Bool
        ) throws(VaultBindingError) -> Child {
            let input = try PipePair.make()
            defer { close(input.read); close(input.write) }
            let out = try PipePair.make()
            defer { close(out.write) }
            var transferred = false
            defer { if !transferred { close(out.read) } }
            let err = try PipePair.make()
            defer { close(err.write); if !transferred { close(err.read) } }
            try setNonblocking(out.read)
            try setNonblocking(err.read)
            observe(.channelsReady(stdout: out.write, stderr: err.write))

            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try check(posix_spawn_file_actions_adddup2(&actions, input.read, STDIN_FILENO))
            try check(posix_spawn_file_actions_adddup2(&actions, out.write, STDOUT_FILENO))
            try check(posix_spawn_file_actions_adddup2(&actions, err.write, STDERR_FILENO))

            var attributes: posix_spawnattr_t?
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            let flags = POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
            try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

            let argv = ([path] + arguments).map { strdup($0) }
            defer { argv.forEach { free($0) } }
            // Fixed keys and approved locale values only. HOME is selected by
            // the app, never the parent's supplied HOME. Status requires
            // neither TMPDIR nor XDG/CLI overrides.
            let locale = parentEnvironment["LANG"] == "en_US.UTF-8" ? "en_US.UTF-8" : "C"
            let environment = ["PATH=/usr/bin:/bin", "LANG=\(locale)", "LC_ALL=\(locale)",
                               "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)"]
            let envp = environment.map { strdup($0) }
            defer { envp.forEach { free($0) } }
            guard argv.allSatisfy({ $0 != nil }), envp.allSatisfy({ $0 != nil }) else {
                throw .spawnFailed(ENOMEM)
            }
            observe(.environmentReady(environment))
            guard maySpawn() else { throw .spawnFailed(ECANCELED) }
            var pid: pid_t = 0
            try check(posix_spawn(&pid, path, &actions, &attributes, argv + [nil], envp + [nil]))
            // The successful syscall immediately establishes ownership. Until
            // this transfer, cleanup kills and reaps the suspended child.
            let child = Child(pid: pid, stdout: out.read, stderr: err.read)
            defer { if !transferred { child.killAndReap(observe: observe) } }
            observe(.spawned(pid))
            transferred = true
            return child
        }

        func closePipes() { close(stdout); close(stderr) }

        func discard(observe: (Event) -> Void) {
            killAndReap(observe: observe)
            closePipes()
        }

        func killAndReap(observe: (Event) -> Void) {
            if kill(pid, SIGKILL) == 0 { observe(.signalled(pid, SIGKILL)) }
            var status: Int32 = 0
            var waited: pid_t
            repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
            if waited == pid { observe(.reaped(pid, status)) }
        }

        private static func check(_ error: Int32) throws(VaultBindingError) {
            guard error == 0 else { throw .spawnFailed(error) }
        }

        private static func setNonblocking(_ fd: Int32) throws(VaultBindingError) {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw .spawnFailed(errno) }
        }
    }

    private struct PipePair {
        let read: Int32
        let write: Int32

        static func make() throws(VaultBindingError) -> PipePair {
            // Darwin first exposes atomic close-on-exec pipes in macOS 27.
            // Older systems fail this status check closed; pipe+fcntl would
            // let an unrelated concurrent spawn inherit a writable endpoint.
            // Resolve the public macOS 27 API without requiring a 27 SDK to
            // build the rest of the app. Keep the system library open here.
            guard #available(macOS 27, *),
                  let library = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_LOCAL) else {
                throw .spawnFailed(ENOTSUP)
            }
            defer { dlclose(library) }
            guard let symbol = dlsym(library, "pipe2") else { throw .spawnFailed(ENOTSUP) }
            typealias Pipe2 = @convention(c) (UnsafeMutablePointer<Int32>, Int32) -> Int32
            let pipe2 = unsafeBitCast(symbol, to: Pipe2.self)
            var fds: [Int32] = [-1, -1]
            guard pipe2(&fds, O_CLOEXEC) == 0 else { throw .spawnFailed(errno) }
            for index in fds.indices where fds[index] <= STDERR_FILENO {
                // Keep dup2 actions independent even if the parent entered
                // with one of its standard descriptors closed.
                let replacement = fcntl(fds[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                guard replacement >= 0 else {
                    let code = errno
                    fds.forEach { close($0) }
                    throw .spawnFailed(code)
                }
                close(fds[index])
                fds[index] = replacement
            }
            return PipePair(read: fds[0], write: fds[1])
        }
    }

    private struct Capture {
        let descriptor: Int32
        let cap: Int
        var data = Data()
        var truncated = false
        var eof = false

        mutating func drain(_ scratch: inout [UInt8]) throws -> Bool {
            guard !eof else { return false }
            let count = scratch.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                let kept = min(count, cap - data.count)
                data.append(contentsOf: scratch.prefix(kept))
                truncated = truncated || count > kept
                return true
            }
            if count == 0 { eof = true; return false }
            let code = errno
            if code == EAGAIN || code == EWOULDBLOCK || code == EINTR { return false }
            throw VaultBindingError.spawnFailed(code)
        }
    }
}
#endif
