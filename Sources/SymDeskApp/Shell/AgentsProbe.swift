import Foundation
import SymBrainCore
import SymairaCLIRunner

/// Decides whether a harness exists on this Mac, from `symbrain doctor --json`
/// (any harness with `config_found`). The result drives the automatic mode of
/// the Agents area; it never changes a harness, a profile or the CLI.
///
/// The probe runs in its own task, owned by this object, not in a view's
/// `.task`: SwiftUI cancels a view task when the window rebuilds during
/// launch, and a cancelled probe must not read as "symbrain unreachable". A
/// newer refresh supersedes an older one; an error or a cancellation keeps the
/// last known result.
@MainActor
final class AgentsProbe: ObservableObject {
    /// One harness as the doctor report states it; the only fields the
    /// decision needs.
    struct Harness: Equatable, Sendable {
        let name: String
        let configFound: Bool
    }

    enum Outcome: Equatable, Sendable {
        /// At least one harness has a readable config; the names, in report order.
        case detected([String])
        /// `symbrain` answered and no harness config was found.
        case noHarness
        /// No `symbrain` binary: the same as no harness, and never an error.
        case binaryMissing
        /// `symbrain` is there but did not answer in time or failed.
        case failed(String)
    }

    private struct TimedOut: Error {}

    /// How long `symbrain doctor --json` may take.
    static let defaultTimeout: Duration = .seconds(10)
    /// A result older than this is refreshed when the app becomes active.
    static let staleAfter: TimeInterval = 3600
    /// After a failed probe the next automatic one waits `retryBase`, then
    /// twice that, and so on, never longer than `retryCap`. A manual check,
    /// a changed setting or an answer resets it.
    nonisolated static let retryBase: TimeInterval = 60
    nonisolated static let retryCap: TimeInterval = 600

    /// Cached from the last answer; false until a probe says otherwise.
    @Published private(set) var detected: Bool
    @Published private(set) var detectedAt: Date?
    /// The last completed probe in this run, or nil before the first one.
    @Published private(set) var outcome: Outcome?
    @Published private(set) var isChecking = false
    /// Probes in a row that ended in an error or a timeout.
    @Published private(set) var consecutiveFailures = 0
    private(set) var lastFailureAt: Date?

    private let defaults: UserDefaults
    private let timeout: Duration
    private let now: () -> Date
    private var current: Task<Void, Never>?
    private var generation = 0

    init(
        defaults: UserDefaults = .standard, timeout: Duration = AgentsProbe.defaultTimeout,
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.timeout = timeout
        self.now = now
        detected = defaults.bool(forKey: AgentsPreferenceKey.detected)
        detectedAt = defaults.object(forKey: AgentsPreferenceKey.detectedAt) as? Date
    }

    var isStale: Bool {
        guard let detectedAt else { return true }
        return now().timeIntervalSince(detectedAt) > Self.staleAfter
    }

    /// The wait before the next automatic probe after `failures` failures in a row.
    nonisolated static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(retryCap, retryBase * pow(2, Double(min(failures, 16) - 1)))
    }

    /// Whether an automatic caller (app activation) may start a probe now:
    /// none is running, the cached answer is old, and a recent failure has
    /// waited out its backoff. A manual check does not ask.
    func isDueForAutomaticRefresh() -> Bool {
        guard !isChecking, isStale else { return false }
        guard consecutiveFailures > 0, let lastFailureAt else { return true }
        return now() >= lastFailureAt.addingTimeInterval(Self.retryDelay(afterFailures: consecutiveFailures))
    }

    /// Forget past failures, e.g. after the user changed where `symbrain` is.
    func resetBackoff() {
        consecutiveFailures = 0
        lastFailureAt = nil
    }

    /// The running probe's task, if one is running.
    var runningTask: Task<Void, Never>? { isChecking ? current : nil }

    /// Stops the running probe (its process is terminated) without a result.
    func cancel() {
        generation += 1
        current?.cancel()
        current = nil
        isChecking = false
    }

    // MARK: - Classification

    nonisolated static func harnesses(in report: BrainDoctorReport) -> [Harness] {
        report.harnesses.map { Harness(name: $0.name, configFound: $0.configFound) }
    }

    nonisolated static func classify(_ harnesses: [Harness]) -> Outcome {
        let found = harnesses.filter(\.configFound).map(\.name)
        return found.isEmpty ? .noHarness : .detected(found)
    }

    // MARK: - Refresh

    /// Starts a probe and returns its task. The runner is called once, off
    /// the caller's task; cancelling the caller does not cancel the probe.
    @discardableResult
    func refresh(_ run: @escaping @Sendable () async throws -> [Harness]) -> Task<Void, Never> {
        generation += 1
        let mine = generation
        current?.cancel()
        isChecking = true
        let timeout = timeout
        let task = Task { @MainActor [weak self] in
            let result: Result<[Harness], Error>
            do {
                result = .success(try await Self.bounded(timeout: timeout, run))
            } catch {
                result = .failure(error)
            }
            self?.finish(result, generation: mine)
        }
        current = task
        return task
    }

    private func finish(_ result: Result<[Harness], Error>, generation mine: Int) {
        // A newer probe owns the state now.
        guard mine == generation else { return }
        isChecking = false
        switch result {
        case .success(let harnesses):
            resetBackoff()
            let outcome = Self.classify(harnesses)
            if case .detected = outcome {
                record(outcome: outcome, detected: true)
            } else {
                record(outcome: outcome, detected: false)
            }
        case .failure(let error):
            // A cancelled probe says nothing about the CLI.
            if error is CancellationError || Task.isCancelled { return }
            if case CLIRunnerError.binaryNotFound = error {
                resetBackoff()
                record(outcome: .binaryMissing, detected: false)
                return
            }
            // A failure keeps the last answer (`detected`, `detectedAt`) and
            // only records that it happened, for the backoff.
            consecutiveFailures += 1
            lastFailureAt = now()
            if error is TimedOut {
                outcome = .failed("symbrain did not respond in time. Check that it runs, then try again.")
            } else if case CLIRunnerError.timeout = error {
                outcome = .failed("symbrain did not respond in time. Check that it runs, then try again.")
            } else if let failure = error as? BrainConnectionError {
                outcome = .failed(failure.message)
            } else {
                outcome = .failed(formatError(error).message)
            }
        }
    }

    /// An answer replaces the cached result and its timestamp.
    private func record(outcome: Outcome, detected newValue: Bool) {
        self.outcome = outcome
        detected = newValue
        let stamp = now()
        detectedAt = stamp
        defaults.set(newValue, forKey: AgentsPreferenceKey.detected)
        defaults.set(stamp, forKey: AgentsPreferenceKey.detectedAt)
    }

    // MARK: - Bounded run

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
            try? await Task.sleep(for: timeout)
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
