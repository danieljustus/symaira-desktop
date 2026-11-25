// VaultBoundStatusRunner — D1's execution binding for the pinned binary.
//
// Design r9 §7.4 D1 requires that a value control is enabled only from the
// answer of the *pinned* binary. A pathname check alone cannot establish that:
// `SecStaticCodeCheckValidity` validates the file that is on disk at that
// moment, and `exec` resolves the path again, so a replacement between the two
// steps is the code that runs (review B1).
//
// This file closes that gap on macOS:
//
// 1. the pin validates the resolved real path (identifier, Team `M4744F3TAA`,
//    Apple anchor) and keeps the static code identity (`cdhash`) it checked;
// 2. the child is spawned **suspended** (`POSIX_SPAWN_START_SUSPENDED`);
// 3. while it is still suspended — before it executed a single instruction of
//    its `main` — the running process is resolved to a code object
//    (`SecCodeCopyGuestWithAttributes` by pid) and validated with
//    `SecCodeCheckValidity` against the *same* requirement, and its `cdhash`
//    must equal the one the static check produced;
// 4. only then is the child resumed. A mismatch kills it and its output is
//    never read, so no decision is ever made from unvalidated code.
//
// The runner is deliberately limited to **value-free** commands: its stdio is
// an anonymous (already unlinked) temporary file, not a pipe, which keeps the
// implementation free of pipe-drain deadlocks. It therefore must never be used
// for `access reveal`, `access copy` or `access totp` — those belong to D3 and
// need a design where no value reaches a file descriptor we own.

#if os(macOS)
import Darwin
import Foundation
import Security
import SymairaCLIRunner

/// What a code check actually validated, in a form that can be compared with
/// the running process' own code identity.
public struct VaultCodeIdentity: Sendable, Equatable {
    /// The resolved real path the static check ran on.
    public let path: String
    /// The code directory hash (`kSecCodeInfoUnique`) of that exact file.
    public let cdhash: String
    public let teamIdentifier: String?
    public let identifier: String

    public init(path: String, cdhash: String, teamIdentifier: String?, identifier: String) {
        self.path = path
        self.cdhash = cdhash
        self.teamIdentifier = teamIdentifier
        self.identifier = identifier
    }
}

/// The one code requirement §4.2.9 defines, used by the static check and by the
/// running-child check so both cannot drift apart.
public enum VaultCodeRequirement {
    public static func text(identifier: String, team: String) -> String {
        "identifier \"\(identifier)\" and anchor apple generic"
            + " and certificate leaf[subject.OU] = \"\(team)\""
    }

    public static func make(identifier: String, team: String) -> SecRequirement? {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(
            text(identifier: identifier, team: team) as CFString, [], &requirement
        )
        guard status == errSecSuccess else { return nil }
        return requirement
    }

    /// Hex form of a `cdhash` value; `nil` when the value is absent or not a
    /// hash.
    static func cdhashString(_ value: Any?) -> String? {
        if let data = value as? Data {
            guard !data.isEmpty else { return nil }
            return data.map { String(format: "%02x", $0) }.joined()
        }
        if let data = value as? NSData {
            return cdhashString(data as Data)
        }
        if let text = value as? String, !text.isEmpty {
            return text.lowercased()
        }
        return nil
    }
}

/// Validates the code object of a **running** process.
public protocol VaultRunningCodeValidating: Sendable {
    /// - Returns: `true` only when the process `pid` runs the same code object
    ///   (same `cdhash`, Team and identifier) the static pin validated.
    func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool
}

/// The production validator: guest code by pid, the pinned requirement, and the
/// static `cdhash`.
public struct SecCodeGuestValidator: VaultRunningCodeValidating {
    public let team: String
    public let identifier: String

    public init(
        team: String = VaultBinaryPin.teamIdentifier,
        identifier: String = VaultBinaryPin.toolIdentifier
    ) {
        self.team = team
        self.identifier = identifier
    }

    public func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool {
        guard pid > 0 else { return false }
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest else {
            return false
        }
        // 1. The same requirement the static pin used, evaluated against the
        //    code object that is actually mapped in the running process.
        guard let requirement = VaultCodeRequirement.make(identifier: identifier, team: team),
              SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else {
            return false
        }

        // 2. The running process must be the file the pin resolved, not another
        //    Team-signed symvault started from a different location.
        var pathBuffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLength = pathBuffer.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return 0 }
            return proc_pidpath(pid, base, UInt32(raw.count))
        }
        guard pathLength > 0 else { return false }
        let runningPath = String(decoding: pathBuffer.prefix { $0 != 0 }, as: UTF8.self)
        guard Self.normalizedPath(URL(fileURLWithPath: runningPath))
            == Self.normalizedPath(URL(fileURLWithPath: expected.path)) else {
            return false
        }

        // 3. …and that file must still be the build the static check validated.
        //    `SecCodeCopyStaticCode` reads the executable behind the running
        //    process, so a replacement with different code fails here. Residual:
        //    a file swapped back between `exec` and this check compares equal;
        //    requirement check (1) still describes the loaded code.
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess,
              let staticCode,
              let running = Self.identity(of: staticCode) else {
            return false
        }
        return running.cdhash == expected.cdhash
            && running.identifier == expected.identifier
            && running.teamIdentifier == expected.teamIdentifier
    }

    static func normalizedPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The code identity of a `SecStaticCode`.
    static func identity(of code: SecStaticCode) -> VaultCodeIdentity? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            code, SecCSFlags(rawValue: kSecCSSigningInformation), &information
        ) == errSecSuccess, let info = information as? [String: Any] else {
            return nil
        }
        guard let cdhash = VaultCodeRequirement.cdhashString(info[kSecCodeInfoUnique as String]),
              let identifier = info[kSecCodeInfoIdentifier as String] as? String else {
            return nil
        }
        return VaultCodeIdentity(
            path: "",
            cdhash: cdhash,
            teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String,
            identifier: identifier
        )
    }
}

/// Why a pinned invocation produced no usable answer.
public enum VaultBindingError: Error, Equatable, Sendable, LocalizedError {
    /// The pin carries no validated code identity, so nothing can be bound.
    case identityUnavailable
    /// The running child is not the code object the pin validated. Its output
    /// was discarded and the child was stopped before it could act.
    case bindingRejected
    /// `posix_spawn` failed with the given errno.
    case spawnFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .identityUnavailable:
            return "The pinned Symaira Vault binary has no verified code identity."
        case .bindingRejected:
            return "The running Symaira Vault process is not the verified binary."
        case .spawnFailed(let code):
            return "The pinned Symaira Vault binary could not be started (errno \(code))."
        }
    }
}

/// Runs value-free commands of the pinned binary under the execution binding.
public protocol VaultPinnedRunning: Sendable {
    func run(
        binary: VaultPinnedBinary,
        arguments: [String],
        timeout: Double
    ) async throws -> CLIResult
}

/// The production runner: spawn suspended, validate the running child, resume,
/// then read the answer.
public struct VaultBoundStatusRunner: VaultPinnedRunning {
    /// A capability document is a few KiB; the bound is only a sanity limit for
    /// an answer this app will reject anyway.
    public static let defaultMaxOutputBytes = 256 * 1024

    public let validator: any VaultRunningCodeValidating
    public let maxOutputBytes: Int

    public init(
        validator: any VaultRunningCodeValidating = SecCodeGuestValidator(),
        maxOutputBytes: Int = VaultBoundStatusRunner.defaultMaxOutputBytes
    ) {
        self.validator = validator
        self.maxOutputBytes = maxOutputBytes
    }

    public func run(
        binary: VaultPinnedBinary,
        arguments: [String],
        timeout: Double
    ) async throws -> CLIResult {
        guard let identity = binary.identity else { throw VaultBindingError.identityUnavailable }
        let validator = self.validator
        return try await VaultSuspendedLaunch.run(
            path: binary.path,
            arguments: arguments,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            validate: { pid in validator.validateRunningChild(pid: pid, expected: identity) }
        )
    }
}

/// Spawn-suspended-validate-resume plumbing. Kept internal so tests can inject
/// the validator and inspect the ordering.
enum VaultSuspendedLaunch {
    static func run(
        path: String,
        arguments: [String],
        timeout: Double,
        maxOutputBytes: Int,
        environment: [String: String]? = nil,
        pollInterval: Duration = .milliseconds(5),
        validate: (Int32) -> Bool
    ) async throws -> CLIResult {
        let stdoutFD = try anonymousFile()
        defer { close(stdoutFD) }
        let stderrFD = try anonymousFile()
        defer { close(stderrFD) }
        let stdinFD = try anonymousFile()
        defer { close(stdinFD) }
        if lseek(stdinFD, 0, SEEK_SET) != 0 { throw VaultBindingError.spawnFailed(errno) }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw VaultBindingError.spawnFailed(errno)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinFD, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrFD, STDERR_FILENO)

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw VaultBindingError.spawnFailed(errno)
        }
        defer { posix_spawnattr_destroy(&attributes) }
        // CLOEXEC_DEFAULT keeps every other descriptor of this app out of the
        // child; START_SUSPENDED is what makes the running-child check binding.
        let flags = POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
        guard posix_spawnattr_setflags(&attributes, Int16(flags)) == 0 else {
            throw VaultBindingError.spawnFailed(errno)
        }

        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv where pointer != nil { free(pointer) } }

        let base = CLIRunner.augmentedEnvironment(ProcessInfo.processInfo.environment)
        let merged = environment.map { base.merging($0) { _, new in new } } ?? base
        var envp: [UnsafeMutablePointer<CChar>?] = merged.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer { for pointer in envp where pointer != nil { free(pointer) } }

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard spawned == 0 else { throw VaultBindingError.spawnFailed(spawned) }

        // 1. The child exists but has not run: decide whether it is the code
        //    object the pin validated.
        guard validate(pid) else {
            kill(pid, SIGKILL)
            reap(pid)
            throw VaultBindingError.bindingRejected
        }

        // 2. It is the validated code object — let it run.
        guard kill(pid, SIGCONT) == 0 else {
            kill(pid, SIGKILL)
            reap(pid)
            throw VaultBindingError.spawnFailed(errno)
        }

        // 3. Wait with a deadline; a cancellation or an expired deadline
        //    terminates this child (by pid, never by name).
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        var status: Int32 = 0
        do {
            while true {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid { break }
                if waited < 0, errno != EINTR { throw VaultBindingError.spawnFailed(errno) }
                if Task.isCancelled {
                    terminate(pid)
                    throw CancellationError()
                }
                if clock.now >= deadline {
                    terminate(pid)
                    throw CLIRunnerError.timeout(seconds: timeout)
                }
                try await Task.sleep(for: pollInterval)
            }
        } catch {
            // A cancellation thrown by `Task.sleep` must not leave the child
            // running: everything that leaves this loop abnormally reaps it.
            terminate(pid)
            throw error
        }

        let out = read(stdoutFD, cap: maxOutputBytes)
        let err = read(stderrFD, cap: maxOutputBytes)
        return CLIResult(
            stdout: out.data,
            stderr: err.data,
            exitCode: exitCode(of: status),
            isTruncated: out.truncated || err.truncated
        )
    }

    // MARK: - Helpers

    /// An already-unlinked 0600 temporary file. Nothing can open it by name and
    /// the last close removes it, so no value-free answer is left behind.
    static func anonymousFile() throws -> Int32 {
        let template = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("symvault-bound.XXXXXX")
        var bytes = Array(template.utf8CString)
        let descriptor = bytes.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return mkstemp(base)
        }
        guard descriptor >= 0 else { throw VaultBindingError.spawnFailed(errno) }
        let name = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        unlink(name)
        return descriptor
    }

    static func reap(_ pid: pid_t) {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
    }

    /// SIGTERM, a short grace period, then SIGKILL. Only ever called with the
    /// pid this runner spawned itself.
    static func terminate(_ pid: pid_t) {
        kill(pid, SIGTERM)
        var status: Int32 = 0
        let graceDeadline = ContinuousClock().now.advanced(by: .milliseconds(500))
        while ContinuousClock().now < graceDeadline {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { return }
            if waited < 0, errno != EINTR { return }
            usleep(5_000)
        }
        kill(pid, SIGKILL)
        reap(pid)
    }

    /// `waitpid` status → the process exit code, or the signal number when it
    /// was killed (`WIFEXITED`/`WEXITSTATUS`/`WIFSIGNALED` are C macros that
    /// Swift does not import).
    static func exitCode(of status: Int32) -> Int32 {
        let terminationSignal = status & 0x7f
        if terminationSignal == 0 { return (status >> 8) & 0xff }
        return terminationSignal
    }

    /// Reads at most `cap` bytes from the start of the anonymous file, and
    /// reports whether the child wrote more than this app will accept.
    static func read(_ descriptor: Int32, cap: Int) -> (data: Data, truncated: Bool) {
        let size = Int(lseek(descriptor, 0, SEEK_END))
        guard size > 0 else { return (Data(), false) }
        let length = min(size, cap)
        var buffer = [UInt8](repeating: 0, count: length)
        let readBytes = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return pread(descriptor, base, length, 0)
        }
        guard readBytes > 0 else { return (Data(), size > cap) }
        return (Data(buffer.prefix(readBytes)), size > cap)
    }
}
#endif
