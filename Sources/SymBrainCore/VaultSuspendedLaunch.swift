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
        stdin: Data? = nil,
        promptLifetime: VaultPromptLifetime? = nil,
        observe: @escaping @Sendable (Event) -> Void = { _ in },
        validate: @escaping @Sendable (pid_t) -> Bool
    ) async throws -> CLIResult {
        try await run(path: path, arguments: arguments, timeout: timeout, maxOutputBytes: maxOutputBytes,
                      parentEnvironment: parentEnvironment, stdin: stdin, promptLifetime: promptLifetime,
                      observe: observe, legacyTypedUnlock: false, validate: validate)
    }

    // Compatibility for metadata sessions only: keep the existing static pin
    // and CLI environment. This is not a fallback for the bound value runner.
    static func runLegacyTypedUnlock(
        path: String, arguments: [String], stdin: Data, timeout: Double,
        promptLifetime: VaultPromptLifetime, observe: @escaping @Sendable (Event) -> Void
    ) async throws -> CLIResult {
        try await run(path: path, arguments: arguments, timeout: timeout,
                      maxOutputBytes: VaultBoundValueRunner.maxOutputBytes,
                      parentEnvironment: CLIRunner.augmentedEnvironment(ProcessInfo.processInfo.environment),
                      stdin: stdin, promptLifetime: promptLifetime, observe: observe,
                      legacyTypedUnlock: true, validate: { _ in true })
    }

    private static func run(
        path: String, arguments: [String], timeout: Double, maxOutputBytes: Int,
        parentEnvironment: [String: String], stdin: Data?, promptLifetime: VaultPromptLifetime?,
        observe: @escaping @Sendable (Event) -> Void, legacyTypedUnlock: Bool,
        validate: @escaping @Sendable (pid_t) -> Bool
    ) async throws -> CLIResult {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0 else { throw CLIRunnerError.timeout(seconds: timeout) }
        let deadline = ContinuousClock.now + .seconds(timeout)
        let lifetime = promptLifetime ?? VaultPromptLifetime()
        let graceful = promptLifetime != nil
        let spawn = Phase<Result<Child, VaultBindingError>>()
        defer { if case .success(let child)? = spawn.abandon() { child.discard(graceful: graceful) } }
        let child = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result<Child, VaultBindingError> { () throws(VaultBindingError) -> Child in
                    try Child.spawn(path: path, arguments: arguments, parentEnvironment: parentEnvironment,
                                    hasInput: stdin != nil, legacyTypedUnlock: legacyTypedUnlock,
                                    lifetime: lifetime, observe: observe) {
                        spawn.isPending && ContinuousClock.now < deadline
                    }
                }
                // If a blocked spawn returns after the caller left, its worker
                // still owns and reaps the late child.
                if !spawn.publish(outcome), case .success(let child) = outcome {
                    child.discard(graceful: graceful)
                }
            }
            return try await awaitPhase(spawn, deadline: deadline, timeout: timeout).get()
        } onCancel: {
            spawn.cancel()
        }
        var input = child.input
        var ownsPID = true
        defer {
            if ownsPID { lifetime.end(child.pid, graceful: graceful) }
            if let input { close(input) }
            child.closeOutput()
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
        let resumeError = lifetime.resume(child.pid)
        if resumeError == ECANCELED { throw CancellationError() }
        guard resumeError == 0 else { throw VaultBindingError.spawnFailed(resumeError) }

        // Only after validation and resume may any input or output move.
        // Advance all pipes fairly and without blocking on a child that is not reading.
        var out = Capture(descriptor: child.stdout, cap: max(0, maxOutputBytes))
        var err = Capture(descriptor: child.stderr, cap: max(0, maxOutputBytes))
        var scratch = [UInt8](repeating: 0, count: 16 * 1024)
        defer { _ = scratch.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        var sent = 0
        var status: Int32
        while true {
            try checkBudget(deadline, timeout: timeout)
            var inputProgress = false
            if let fd = input, let stdin {
                if sent < stdin.count {
                    let count = stdin.withUnsafeBytes { bytes in
                        Darwin.write(fd, bytes.baseAddress?.advanced(by: sent), min(4096, stdin.count - sent))
                    }
                    if count > 0 { sent += count; inputProgress = true }
                    if count < 0 {
                        let code = errno
                        // A CLI refusal can happen before it reads stdin.
                        // Keep its JSON receipt; EPIPE must not kill the app.
                        if code == EPIPE { close(fd); input = nil }
                        else if code != EAGAIN, code != EWOULDBLOCK, code != EINTR {
                            throw VaultBindingError.spawnFailed(code)
                        }
                    }
                }
                if sent == stdin.count, input != nil { close(fd); input = nil }
            }
            let outProgress = try out.drain(&scratch)
            let errProgress = try err.drain(&scratch)
            if out.eof, err.eof {
                do {
                    if let result = try lifetime.poll(child.pid) {
                        ownsPID = false
                        status = result
                        break
                    }
                } catch VaultBindingError.spawnFailed(ECHILD) {
                    ownsPID = false
                    throw VaultBindingError.spawnFailed(ECHILD)
                }
            }
            if !inputProgress, !outProgress, !errProgress { try await Task.sleep(for: pollInterval) }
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
        let input: Int32?
        let lifetime: VaultPromptLifetime

        static func spawn(
            path: String, arguments: [String], parentEnvironment: [String: String],
            hasInput: Bool, legacyTypedUnlock: Bool, lifetime: VaultPromptLifetime,
            observe: @escaping @Sendable (Event) -> Void, maySpawn: () -> Bool
        ) throws(VaultBindingError) -> Child {
            let input = try PipePair.make(legacyTypedUnlock: legacyTypedUnlock)
            var transferred = false
            defer { close(input.read); if !hasInput || !transferred { close(input.write) } }
            if hasInput {
                try setNonblocking(input.write)
                guard fcntl(input.write, F_SETNOSIGPIPE, 1) != -1 else { throw .spawnFailed(errno) }
            }
            let out = try PipePair.make(legacyTypedUnlock: legacyTypedUnlock)
            defer { close(out.write); if !transferred { close(out.read) } }
            let err = try PipePair.make(legacyTypedUnlock: legacyTypedUnlock)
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
            var flags = POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
            if legacyTypedUnlock {
                // Spawn runs on a Dispatch worker, whose inherited signal mask
                // must not block the registry's graceful termination signal.
                var mask = sigset_t()
                sigemptyset(&mask)
                var defaults = sigset_t()
                sigemptyset(&defaults)
                sigaddset(&defaults, SIGTERM)
                try check(posix_spawnattr_setsigmask(&attributes, &mask))
                try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
                flags |= POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
            }
            try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

            let argv = ([path] + arguments).map { strdup($0) }
            defer { argv.forEach { free($0) } }
            // Fixed keys and approved locale values only. HOME is selected by
            // the app, never the parent's supplied HOME. Status requires
            // neither TMPDIR nor XDG/CLI overrides.
            let locale = parentEnvironment["LANG"] == "en_US.UTF-8" ? "en_US.UTF-8" : "C"
            let statusEnvironment = ["PATH=/usr/bin:/bin", "LANG=\(locale)", "LC_ALL=\(locale)",
                                     "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)"]
            let environment = legacyTypedUnlock ? parentEnvironment.map { "\($0.key)=\($0.value)" } : statusEnvironment
            let envp = environment.map { strdup($0) }
            defer { envp.forEach { free($0) } }
            guard argv.allSatisfy({ $0 != nil }), envp.allSatisfy({ $0 != nil }) else {
                throw .spawnFailed(ENOMEM)
            }
            observe(.environmentReady(environment))
            let (code, pid) = lifetime.spawn(observe: observe) {
                guard maySpawn() else { return (ECANCELED, 0) }
                var pid: pid_t = 0
                return (posix_spawn(&pid, path, &actions, &attributes, argv + [nil], envp + [nil]), pid)
            }
            try check(code)
            let child = Child(pid: pid, stdout: out.read, stderr: err.read,
                              input: hasInput ? input.write : nil, lifetime: lifetime)
            observe(.spawned(pid))
            transferred = true
            return child
        }

        func closeOutput() { close(stdout); close(stderr) }

        func discard(graceful: Bool) {
            lifetime.end(pid, graceful: graceful)
            if let input { close(input) }
            closeOutput()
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

        static func make(legacyTypedUnlock: Bool) throws(VaultBindingError) -> PipePair {
            if legacyTypedUnlock { return try makePrivateFIFO() }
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
            return try aboveStdio(fds)
        }

        private static func makePrivateFIFO() throws(VaultBindingError) -> PipePair {
            // Both opens set CLOEXEC atomically. Remove the filesystem name
            // before exec or I/O; stdin bytes live only in the kernel buffer.
            var template = FileManager.default.temporaryDirectory
                .appendingPathComponent("vault-unlock.XXXXXX").path.utf8CString
            guard let directory = template.withUnsafeMutableBufferPointer({ buffer -> String? in
                guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
                return String(cString: base)
            }) else { throw .spawnFailed(errno) }
            defer { rmdir(directory) }
            let path = directory + "/pipe"
            guard mkfifo(path, 0o600) == 0 else { throw .spawnFailed(errno) }
            defer { unlink(path) }
            let read = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard read >= 0 else { throw .spawnFailed(errno) }
            let write = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard write >= 0 else { let code = errno; close(read); throw .spawnFailed(code) }
            guard unlink(path) == 0, fcntl(read, F_SETFL, 0) != -1, fcntl(write, F_SETFL, 0) != -1 else {
                let code = errno
                close(read); close(write)
                throw .spawnFailed(code)
            }
            return try aboveStdio([read, write])
        }

        private static func aboveStdio(_ descriptors: [Int32]) throws(VaultBindingError) -> PipePair {
            var fds = descriptors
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
