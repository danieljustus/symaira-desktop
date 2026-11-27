#if os(macOS)
import Combine
import Darwin
import Foundation
import Security

/// A process-wide rolling budget, shared by all Credentials windows. Only
/// explicitly started approval requests spend it; no delayed request is queued.
@MainActor
public final class VaultRequestBudget {
    public static let application = VaultRequestBudget()
    public static let limitReason = "Three value requests per minute. Wait, then request the value again."
    private let now: () -> ContinuousClock.Instant
    private var starts: [ContinuousClock.Instant] = []

    public init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) { self.now = now }

    public var isFull: Bool {
        let current = now()
        starts.removeAll { $0.duration(to: current) >= .seconds(60) }
        return starts.count >= 3
    }

    var nextAdmission: ContinuousClock.Instant? { isFull ? starts.first?.advanced(by: .seconds(60)) : nil }

    func admit() -> Bool {
        guard !isFull else { return false }
        starts.append(now())
        return true
    }
}

/// Only Vault can check ownership or touch clipboard contents. Keep each exact
/// selector and its original target until that attempt independently settles.
@MainActor
public final class VaultCopyRecovery: ObservableObject {
    public static let application = VaultCopyRecovery(
        file: URL.applicationSupportDirectory.appending(path: "Symaira Brain/vault-copy-recovery.json"),
        legacyID: UserDefaults.standard.string(forKey: "vaultOutstandingCopyID")
    )

    // No eviction: even a younger request that never publishes must not erase
    // the last handle for an older credential. An exact receipt also uses a slot.
    static let pendingLimit = 8
    // 60 s approval + 10 s launch margin + 30 s copy TTL. Evaluate before
    // issuing the exact query, not after a possibly slow response.
    static let registrationWindow = VaultBoundValueRunner.launchDeadlineSeconds + Double(VaultValueClient.copyTTLSeconds)

    struct Owner: Codable, Equatable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        static func current(_ pid: pid_t) -> Self? {
            guard pid > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_pid == UInt32(pid), info.pbi_start_tvsec > 0 else { return nil }
            return Self(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
        }

        var isValid: Bool { pid > 0 && startSeconds > 0 && startMicroseconds < 1_000_000 }

        static func isGone(_ owner: Self) -> Bool {
            if let current = current(owner.pid) { return current != owner }
            // Failure to inspect (e.g. permission denial) is not proof of exit.
            return kill(owner.pid, 0) == -1 && errno == ESRCH
        }
    }

    private struct Pending: Codable, Equatable {
        let id: UUID
        let inFlightAt: Date
        let uptimeAtDispatch: TimeInterval
        let bootSession: UUID?
        let target: VaultClipboardTarget
        // Missing on older rows. Neither value can be reconstructed safely.
        let owner: Owner?
        let ledgerPath: String?
        var recoveryToken: String?
        var copyID: String?

        var hasSelector: Bool { recoveryToken != nil || copyID != nil }
        var isValid: Bool {
            target.isValid && uptimeAtDispatch.isFinite && uptimeAtDispatch >= 0
                && inFlightAt.timeIntervalSinceReferenceDate.isFinite
                && recoveryToken.map(VaultValueClient.validRecoveryToken) != false
                && copyID.map(VaultValueClient.validCopyID) != false
                && owner?.isValid != false
                && ledgerPath.map { $0.hasPrefix("/") && !$0.contains("\0") } != false
                && !(recoveryToken != nil && copyID != nil)
        }
    }

    private struct Stored: Codable, Equatable {
        var pending: [Pending] = []
        var legacyWarning = false
    }

    @MainActor
    private final class Store {
        private let file: URL?
        private var memory: Stored

        init(file: URL? = nil, legacyID: String? = nil) {
            self.file = file
            self.memory = Stored(legacyWarning: legacyID != nil)
        }

        // Only this transaction can change the queue. Never hold the lock
        // across a CLI call or await. Lock the stable sibling, not the inode
        // replaced by rename, and keep it after closing the descriptor.
        func update<T>(_ change: (inout Stored) throws -> T) throws -> T {
            guard let file else {
                var next = memory
                let result = try change(&next)
                memory = next
                return result
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let lockPath = file.appendingPathExtension("lock").path
            let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { _ = close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_uid == geteuid() else { throw CocoaError(.fileWriteUnknown) }
            while flock(fd, LOCK_EX) != 0 {
                guard errno == EINTR else { throw CocoaError(.fileWriteUnknown) }
            }

            let latest: Stored
            do {
                latest = try VaultCopyRecovery.load(file)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                latest = memory // Initial legacy warning, only if the file is absent.
            }
            var next = latest
            let result = try change(&next)
            if next != latest { try VaultCopyRecovery.savePrivately(JSONEncoder().encode(next), to: file) }
            return result
        }
    }

    // Fix 1/2 state has no vault target. Even a valid-looking old selector is
    // unsafe to query against today's default; retain its warning, not a guess.
    private struct LegacyStored: Decodable {
        let legacyWarning: Bool

        init(from decoder: Decoder) throws {
            enum Key: String, CodingKey { case copyID, recoveryToken, inFlightAt, pending, legacyWarning }
            let values = try decoder.container(keyedBy: Key.self)
            guard !values.contains(.pending), !values.contains(.legacyWarning) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            legacyWarning = values.contains(.copyID) || values.contains(.recoveryToken) || values.contains(.inFlightAt)
        }
    }

    @Published public private(set) var hasUnconfirmedCopy: Bool
    private let store: Store
    private let wallNow: () -> Date
    private let uptimeNow: () -> TimeInterval
    private let bootSession: UUID?
    private let owner: Owner?
    private let ownerIsGone: (Owner) -> Bool
    private var activeAttempt: Pending?
    private var recoveredOnLaunch = false

    public convenience init() { self.init(wallNow: { Date() }) }

    convenience init(wallNow: @escaping () -> Date) {
        self.init(store: Store(), wallNow: wallNow, uptimeNow: { 0 }, bootSession: nil,
                  ownerIsGone: Owner.isGone)
    }

    convenience init(file: URL, legacyID: String? = nil, wallNow: @escaping () -> Date = { Date() },
                     uptimeNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                     bootSession: UUID? = VaultCopyRecovery.systemBootSession,
                     ownerIsGone: @escaping (Owner) -> Bool = Owner.isGone) {
        self.init(store: Store(file: file, legacyID: legacyID), wallNow: wallNow, uptimeNow: uptimeNow,
                  bootSession: bootSession, ownerIsGone: ownerIsGone)
    }

    private init(store: Store, wallNow: @escaping () -> Date, uptimeNow: @escaping () -> TimeInterval,
                 bootSession: UUID?, ownerIsGone: @escaping (Owner) -> Bool) {
        self.store = store
        let launch = try? store.update { $0 }
        self.hasUnconfirmedCopy = launch.map { $0.legacyWarning || $0.pending.contains { !$0.hasSelector } } ?? true
        self.wallNow = wallNow
        self.uptimeNow = uptimeNow
        self.bootSession = bootSession
        self.owner = Owner.current(getpid())
        self.ownerIsGone = ownerIsGone
    }

    private static func load(_ file: URL) throws -> Stored {
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(Stored.self, from: data) {
            let tokens = state.pending.compactMap(\.recoveryToken)
            guard state.pending.count <= pendingLimit, state.pending.allSatisfy(\.isValid),
                  Set(tokens).count == tokens.count,
                  Set(state.pending.map(\.id)).count == state.pending.count else { throw CocoaError(.fileReadCorruptFile) }
            return state
        }
        return Stored(legacyWarning: try decoder.decode(LegacyStored.self, from: data).legacyWarning)
    }

    public func dismissUnconfirmedCopyNotice() { hasUnconfirmedCopy = false }

    public func recoverOnLaunch(using client: any VaultClipboardOperating,
                                handshake: VaultAccessHandshake = VaultAccessHandshake()) async {
        guard !recoveredOnLaunch else { return }
        recoveredOnLaunch = true
        guard let launchState = try? store.update({ $0 }) else { hasUnconfirmedCopy = true; return }
        var couldNotRecover = launchState.legacyWarning
        var support: [VaultClipboardTarget: Bool] = [:]
        for attempt in launchState.pending {
            if Task.isCancelled {
                couldNotRecover = true
                break
            }
            // Never query or mutate a live producer's marker. Older rows and
            // tokenless interruptions are warning-only; keep them intact.
            guard let producer = attempt.owner, attempt.hasSelector else { couldNotRecover = true; continue }
            guard ownerIsGone(producer) else { continue }
            guard matchesLedger(attempt) else { couldNotRecover = true; continue }
            if let token = attempt.recoveryToken {
                let available: Bool
                if let cached = support[attempt.target] {
                    available = cached
                } else {
                    available = await handshake.supportsClipboardRecoveryToken(target: attempt.target)
                    support[attempt.target] = available
                }
                // Snapshot the fence before the query. A reply observed after
                // the deadline does not make a query started early conclusive.
                let expiredBeforeQuery = hasPassedRegistrationWindow(attempt)
                do {
                    guard available, matchesLedger(attempt) else { couldNotRecover = true; continue }
                    let outcome = try await client.clipboardClear(recoveryToken: token, target: attempt.target)
                    if !matchesLedger(attempt) { couldNotRecover = true }
                    else if outcome != .notFound || expiredBeforeQuery, !settle(attempt) { couldNotRecover = true }
                } catch {
                    couldNotRecover = true
                }
            } else if let copyID = attempt.copyID {
                if !(await clearReceipt(copyID, settling: attempt, using: client)) { couldNotRecover = true }
            }
        }
        hasUnconfirmedCopy = couldNotRecover
    }

    private func hasPassedRegistrationWindow(_ attempt: Pending) -> Bool {
        guard wallNow().timeIntervalSince(attempt.inFlightAt) >= Self.registrationWindow else { return false }
        if let then = attempt.bootSession, let now = bootSession, then != now { return true }
        // A fast-forwarded wall clock must not close the window within the
        // same boot. If boot identity is unavailable, err on the side of keeping the marker.
        return uptimeNow() - attempt.uptimeAtDispatch >= Self.registrationWindow
    }

    func beginCopy(supportsRecoveryToken: Bool, target: VaultClipboardTarget) throws -> (id: UUID, token: String?) {
        guard activeAttempt == nil else { throw VaultValueError.cli(code: "copy_in_progress", exitCode: 1) }
        guard target.isValid, let owner else {
            throw VaultValueError.cli(code: "copy_recovery_unavailable", exitCode: 1)
        }
        do {
            let attempt = try store.update { state in
                guard state.pending.count < Self.pendingLimit else {
                    throw VaultValueError.cli(code: "copy_recovery_queue_full", exitCode: 1)
                }
                guard let ledgerPath = Self.realPath(target.vaultPath) else { throw CocoaError(.fileReadNoSuchFile) }
                let token = supportsRecoveryToken ? try Self.makeRecoveryToken() : nil
                if let token, state.pending.contains(where: { $0.recoveryToken == token }) {
                    throw CocoaError(.fileWriteUnknown)
                }
                let attempt = Pending(id: UUID(), inFlightAt: wallNow(), uptimeAtDispatch: uptimeNow(),
                                      bootSession: bootSession, target: target, owner: owner,
                                      ledgerPath: ledgerPath, recoveryToken: token)
                state.pending.append(attempt)
                return attempt
            }
            activeAttempt = attempt
            return (attempt.id, attempt.recoveryToken)
        } catch let error as VaultValueError {
            throw error
        } catch {
            throw VaultValueError.cli(code: "copy_recovery_unavailable", exitCode: 1)
        }
    }

    func finishCopy() { activeAttempt = nil }

    @discardableResult
    func record(_ receipt: VaultCopyReceipt, attemptID: UUID,
                using client: any VaultClipboardOperating) -> Task<Void, Never>? {
        guard VaultValueClient.validCopyID(receipt.copyID), let original = activeAttempt,
              original.id == attemptID else { return nil }
        var updated = original
        updated.copyID = receipt.copyID
        updated.recoveryToken = nil
        let attempt: Pending
        do {
            let replaced = try store.update { state in
                guard let index = state.pending.firstIndex(of: original) else { return false }
                state.pending[index] = updated
                return true
            }
            // Do not resurrect a missing row, but a valid receipt is still
            // enough for the owner to attempt its immediate exact fallback.
            attempt = replaced ? updated : original
        } catch {
            // A failed write leaves the old marker; the exact receipt can
            // still be used for a fallback, then settle that unchanged row.
            attempt = original
        }
        guard !receipt.clearerStarted else { return nil }
        // No detached clearer means we must not wait for expiry or relaunch.
        // This cleanup outlives cancellation of the now-completed UI request.
        return Task { @MainActor in
            let cleared: Bool
            if let token = original.recoveryToken {
                cleared = await clearTokenNow(token, settling: attempt, using: client)
            } else {
                cleared = await clearReceipt(receipt.copyID, settling: attempt, using: client)
            }
            if !cleared { hasUnconfirmedCopy = true }
        }
    }

    private func clearTokenNow(_ token: String, settling attempt: Pending, using client: any VaultClipboardOperating) async -> Bool {
        guard matchesLedger(attempt) else { return false }
        do {
            let outcome = try await client.clipboardClear(recoveryToken: token, target: attempt.target)
            // A miss here is unexpected: the receipt proves publication. Keep
            // the promoted copy ID for a future exact query rather than discarding it.
            return outcome != .notFound && matchesLedger(attempt) && settle(attempt)
        } catch { return false }
    }

    private func clearReceipt(_ copyID: String, settling attempt: Pending, using client: any VaultClipboardOperating) async -> Bool {
        guard matchesLedger(attempt) else { return false }
        do {
            _ = try await client.clipboardClear(copyID: copyID, target: attempt.target)
        } catch VaultValueError.cli(code: "copy_not_found", exitCode: 2) {
            // An existing receipt establishes that registration already completed.
        } catch {
            return false
        }
        return matchesLedger(attempt) && settle(attempt)
    }

    private func settle(_ attempt: Pending) -> Bool {
        // Compare the full row, including its exact selector. If another
        // process already replaced or removed it, do not touch the new state.
        do {
            return try store.update { state in
                guard matchesLedger(attempt) else { return false }
                guard let index = state.pending.firstIndex(of: attempt) else { return true }
                state.pending.remove(at: index)
                return true
            }
        } catch {
            return false
        }
    }

    private func matchesLedger(_ attempt: Pending) -> Bool {
        guard let original = attempt.ledgerPath, let current = Self.realPath(attempt.target.vaultPath) else { return false }
        return original.utf8.elementsEqual(current.utf8)
    }

    nonisolated static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    private static let systemBootSession: UUID? = {
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        let result = bytes.withUnsafeMutableBytes { sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0) }
        guard result == 0, size > 0, size <= bytes.count else { return nil }
        let text = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return UUID(uuidString: text)
    }()

    private static func makeRecoveryToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func savePrivately(_ data: Data, to file: URL) throws {
        // mkostemp creates a mode-0600, close-on-exec sibling. Flush it before
        // an atomic rename so force-stop cannot leave partial recovery state.
        var template = file.appendingPathExtension("XXXXXX").path.utf8CString
        let fd = template.withUnsafeMutableBufferPointer { mkostemp($0.baseAddress!, O_CLOEXEC) }
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { template.withUnsafeBufferPointer { _ = unlink($0.baseAddress!) } }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard template.withUnsafeBufferPointer({ rename($0.baseAddress!, file.path) }) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
#endif
