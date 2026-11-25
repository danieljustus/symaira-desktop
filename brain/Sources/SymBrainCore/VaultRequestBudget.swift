#if os(macOS)
import Foundation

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

/// One copy can own the system clipboard at a time. Only its opaque, validated
/// ID is persisted; Vault alone can inspect or clear clipboard contents.
@MainActor
public final class VaultCopyRecovery {
    public static let application = VaultCopyRecovery(defaults: .standard)
    private static let defaultsKey = "vaultOutstandingCopyID"
    private let defaults: UserDefaults?
    private var copyID: String?
    private var recoveredOnLaunch = false
    private var deadlineTask: Task<Void, Never>?

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        self.copyID = defaults?.string(forKey: Self.defaultsKey).flatMap { VaultValueClient.validCopyID($0) ? $0 : nil }
    }

    public func recoverOnLaunch(using client: any VaultClipboardOperating) async {
        guard !recoveredOnLaunch else { return }
        recoveredOnLaunch = true
        guard let copyID else { return }
        await clear(copyID, using: client)
    }

    func record(_ receipt: VaultCopyReceipt, using client: any VaultClipboardOperating) {
        guard VaultValueClient.validCopyID(receipt.copyID) else { return }
        copyID = receipt.copyID
        defaults?.set(receipt.copyID, forKey: Self.defaultsKey)
        deadlineTask?.cancel()
        deadlineTask = nil
        // Vault normally schedules and owns this. If spawning its clearer
        // failed, issue only the same guarded state command at the deadline.
        if !receipt.clearerStarted {
            let delay = min(30, max(0, receipt.expiresAt.timeIntervalSinceNow))
            deadlineTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                await self?.clear(receipt.copyID, using: client)
            }
        }
    }

    private func clear(_ expectedID: String, using client: any VaultClipboardOperating) async {
        guard copyID == expectedID else { return }
        do {
            _ = try await client.clipboardClear(copyID: expectedID, profile: nil)
        } catch VaultValueError.cli(code: "copy_not_found", exitCode: 2) {
            // The ledger no longer owns this ID; there is no safe clear left.
        } catch {
            // Do not retry automatically in this process. Keep the ID for a
            // subsequent launch; neither this path nor quit touches the pasteboard.
            return
        }
        guard copyID == expectedID else { return }
        copyID = nil
        defaults?.removeObject(forKey: Self.defaultsKey)
    }
}
#endif