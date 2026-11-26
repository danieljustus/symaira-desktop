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

    private struct Pending: Codable, Equatable {
        let id: UUID
        let inFlightAt: Date
        let uptimeAtDispatch: TimeInterval
        let bootSession: UUID?
        let target: VaultClipboardTarget
        var recoveryToken: String?
        var copyID: String?

        var hasSelector: Bool { recoveryToken != nil || copyID != nil }
        var isValid: Bool {
            target.isValid && uptimeAtDispatch.isFinite && uptimeAtDispatch >= 0
                && inFlightAt.timeIntervalSinceReferenceDate.isFinite
                && recoveryToken.map(VaultValueClient.validRecoveryToken) != false
                && copyID.map(VaultValueClient.validCopyID) != false
                && !(recoveryToken != nil && copyID != nil)
        }
    }

    private struct Stored: Codable {
        var pending: [Pending] = []
        var legacyWarning = false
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
    private let save: (Stored) throws -> Void
    private let wallNow: () -> Date
    private let uptimeNow: () -> TimeInterval
    private let bootSession: UUID?
    private let loadFailed: Bool
    private let launchAttempts: [Pending]
    private var stored: Stored
    private var copying = false
    private var recoveredOnLaunch = false

    public convenience init() { self.init(wallNow: { Date() }) }

    convenience init(wallNow: @escaping () -> Date) {
        self.init(stored: Stored(), loadFailed: false, wallNow: wallNow, uptimeNow: { 0 }, bootSession: nil) { _ in }
    }

    convenience init(file: URL, legacyID: String? = nil, wallNow: @escaping () -> Date = { Date() },
                     uptimeNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                     bootSession: UUID? = VaultCopyRecovery.systemBootSession) {
        let loaded: Stored
        let failed: Bool
        do {
            loaded = try Self.load(file)
            failed = false
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            loaded = Stored(legacyWarning: legacyID != nil)
            failed = false
        } catch {
            loaded = Stored()
            failed = true
        }
        self.init(stored: loaded, loadFailed: failed, wallNow: wallNow, uptimeNow: uptimeNow, bootSession: bootSession) { state in
            try Self.savePrivately(JSONEncoder().encode(state), to: file)
        }
    }

    private init(stored: Stored, loadFailed: Bool, wallNow: @escaping () -> Date, uptimeNow: @escaping () -> TimeInterval,
                 bootSession: UUID?, save: @escaping (Stored) throws -> Void) {
        self.stored = stored
        self.loadFailed = loadFailed
        self.launchAttempts = stored.pending
        self.hasUnconfirmedCopy = loadFailed || stored.legacyWarning || stored.pending.contains { !$0.hasSelector }
        self.wallNow = wallNow
        self.uptimeNow = uptimeNow
        self.bootSession = bootSession
        self.save = save
    }

    private static func load(_ file: URL) throws -> Stored {
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(Stored.self, from: data) {
            guard state.pending.count <= pendingLimit, state.pending.allSatisfy(\.isValid),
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
        var couldNotRecover = loadFailed || stored.legacyWarning
        var support: [VaultClipboardTarget: Bool] = [:]
        for attempt in launchAttempts {
            guard stored.pending.contains(attempt) else { continue }
            if Task.isCancelled {
                couldNotRecover = true
                break
            }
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
                    guard available else { couldNotRecover = true; continue }
                    let outcome = try await client.clipboardClear(recoveryToken: token, target: attempt.target)
                    if outcome != .notFound || expiredBeforeQuery { settle(attempt) }
                } catch {
                    couldNotRecover = true
                }
            } else if attempt.copyID != nil {
                if !(await clearReceipt(attempt, using: client)) { couldNotRecover = true }
            } else {
                // No exact query is possible for an interrupted older CLI.
                // Retain a durable aggregate warning without tying up slots.
                couldNotRecover = true
                settle(attempt, legacyWarning: true)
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
        guard !copying else { throw VaultValueError.cli(code: "copy_in_progress", exitCode: 1) }
        guard !loadFailed, target.isValid else { throw VaultValueError.cli(code: "copy_recovery_unavailable", exitCode: 1) }
        guard stored.pending.count < Self.pendingLimit else { throw VaultValueError.cli(code: "copy_recovery_queue_full", exitCode: 1) }
        do {
            let token = supportsRecoveryToken ? try Self.makeRecoveryToken() : nil
            let attempt = Pending(id: UUID(), inFlightAt: wallNow(), uptimeAtDispatch: uptimeNow(),
                                  bootSession: bootSession, target: target, recoveryToken: token)
            var next = stored
            next.pending.append(attempt)
            try save(next)
            stored = next
            copying = true
            return (attempt.id, token)
        } catch {
            throw VaultValueError.cli(code: "copy_recovery_unavailable", exitCode: 1)
        }
    }

    func finishCopy() { copying = false }

    func record(_ receipt: VaultCopyReceipt, attemptID: UUID, using client: any VaultClipboardOperating) {
        guard VaultValueClient.validCopyID(receipt.copyID),
              let index = stored.pending.firstIndex(where: { $0.id == attemptID }) else { return }
        var next = stored
        next.pending[index].copyID = receipt.copyID
        next.pending[index].recoveryToken = nil
        next.legacyWarning = false
        let attempt = next.pending[index]
        // Failed writes leave the old token on disk. In this process we still
        // know the exact ID and can arrange its usual fallback at the deadline.
        try? save(next)
        stored = next
        if !receipt.clearerStarted {
            let delay = fallbackDelay(for: receipt)
            Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, stored.pending.contains(attempt) else { return }
                _ = await clearReceipt(attempt, using: client)
            }
        }
    }

    func fallbackDelay(for receipt: VaultCopyReceipt) -> Double {
        min(Double(VaultValueClient.copyTTLSeconds), max(0, receipt.expiresAt.timeIntervalSince(wallNow())))
    }

    private func clearReceipt(_ attempt: Pending, using client: any VaultClipboardOperating) async -> Bool {
        guard let copyID = attempt.copyID else { return false }
        do {
            _ = try await client.clipboardClear(copyID: copyID, target: attempt.target)
        } catch VaultValueError.cli(code: "copy_not_found", exitCode: 2) {
            // An existing receipt establishes that registration already completed.
        } catch {
            return false
        }
        settle(attempt)
        return true
    }

    private func settle(_ attempt: Pending, legacyWarning: Bool = false) {
        guard let index = stored.pending.firstIndex(of: attempt) else { return }
        var next = stored
        next.pending.remove(at: index)
        next.legacyWarning = next.legacyWarning || legacyWarning
        // One exact outcome updates one row. On write error, replay is safe.
        if (try? save(next)) != nil { stored = next }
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
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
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
