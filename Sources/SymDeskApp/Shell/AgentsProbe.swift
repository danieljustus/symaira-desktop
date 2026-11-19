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

    /// Cached from the last answer; false until a probe says otherwise.
    @Published private(set) var detected: Bool
    @Published private(set) var detectedAt: Date?
    /// The last completed probe in this run, or nil before the first one.
    @Published private(set) var outcome: Outcome?
    @Published private(set) var isChecking = false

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
                record(outcome: .binaryMissing, detected: false)
            } else if error is TimedOut {
                outcome = .failed("symbrain did not respond in time. Check that it runs, then try again.")
            } else if case CLIRunnerError.timeout = error {
                outcome = .failed("symbrain did not respond in time. Check that it runs, then try again.")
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
    /// caller; the timeout also cancels the operation.
    nonisolated static func bounded<T: Sendable>(
        timeout: Duration, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            let work = Task {
                do { once.resume(.success(try await operation())) } catch { once.resume(.failure(error)) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if once.resume(.failure(TimedOut())) { work.cancel() }
            }
        }
    }
}

/// Resumes a continuation exactly once, from whichever task gets there first.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    /// Returns true if this call resumed the continuation.
    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        guard let pending else { return false }
        pending.resume(with: result)
        return true
    }
}
