#if os(macOS)
import AppKit
import Darwin
import Foundation
import os

/// The app may quit before the task's cancellation defer runs. Serialize quit,
/// spawn, signals and reaping so a PID is never signalled after being reaped.
/// Only the directly spawned command is registered, not Vault's detached clearer.
public final class VaultPromptLifetime: Sendable {
    public static let application = VaultPromptLifetime()
    @MainActor private static let terminationObserver = application.observeTermination(in: .default)
    private static let grace: Duration = .milliseconds(250)

    private struct State: Sendable {
        var quitting = false
        var children: [pid_t: @Sendable (VaultSuspendedLaunch.Event) -> Void] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// Install once from each app entry point. The observer runs inline on
    /// AppKit's posting thread, not in a Task that could outlive quit.
    @MainActor public static func installApplicationTerminationObserver() {
        _ = terminationObserver
    }

    func observeTermination(in center: NotificationCenter) -> NSObjectProtocol {
        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [self] _ in
            applicationWillTerminate()
        }
    }

    func spawn(
        observe: @escaping @Sendable (VaultSuspendedLaunch.Event) -> Void,
        _ body: () -> (Int32, pid_t)
    ) -> (Int32, pid_t) {
        state.withLockUnchecked { state in
            guard !state.quitting else { return (ECANCELED, 0) }
            let (code, pid) = body()
            if code == 0 { state.children[pid] = observe }
            return (code, pid)
        }
    }

    func resume(_ pid: pid_t) -> Int32 {
        state.withLock { state in
            guard !state.quitting, let observe = state.children[pid] else { return ECANCELED }
            if kill(pid, SIGCONT) != 0 { return errno }
            observe(.signalled(pid, SIGCONT))
            return 0
        }
    }

    /// nil = still running; a missing PID was already reaped by quit.
    func poll(_ pid: pid_t) throws -> Int32? {
        try state.withLock { state in
            guard let observe = state.children[pid] else { throw CancellationError() }
            var status: Int32 = 0
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                state.children.removeValue(forKey: pid)
                observe(.reaped(pid, status))
                return status
            }
            if waited >= 0 || errno == EINTR { return nil }
            let code = errno
            if code == ECHILD { state.children.removeValue(forKey: pid) }
            throw VaultBindingError.spawnFailed(code)
        }
    }

    func end(_ pid: pid_t, graceful: Bool) {
        state.withLock { state in
            guard state.children[pid] != nil else { return }
            Self.terminate([pid], in: &state, graceful: graceful)
        }
    }

    /// Call synchronously before AppKit exits. This also fences late spawns.
    private func applicationWillTerminate() {
        state.withLock { state in
            state.quitting = true
            Self.terminate(Array(state.children.keys), in: &state, graceful: true)
        }
    }

    private static func terminate(_ pids: [pid_t], in state: inout State, graceful: Bool) {
        if graceful {
            for pid in pids { signal(pid, SIGTERM, in: state) }
            let deadline = ContinuousClock.now + grace
            while ContinuousClock.now < deadline {
                for pid in pids where state.children[pid] != nil { reap(pid, in: &state, options: WNOHANG) }
                if !pids.contains(where: { state.children[$0] != nil }) { return }
                usleep(5_000)
            }
        }
        for pid in pids where state.children[pid] != nil {
            signal(pid, SIGKILL, in: state)
            reap(pid, in: &state, options: 0)
        }
    }

    private static func signal(_ pid: pid_t, _ number: Int32, in state: State) {
        if kill(pid, number) == 0 { state.children[pid]?(.signalled(pid, number)) }
    }

    private static func reap(_ pid: pid_t, in state: inout State, options: Int32) {
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, options) } while waited < 0 && errno == EINTR
        if waited == pid {
            state.children.removeValue(forKey: pid)?(.reaped(pid, status))
        } else if waited < 0, errno == ECHILD {
            state.children.removeValue(forKey: pid)
        }
    }
}
#endif