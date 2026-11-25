#if os(macOS)
import Combine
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

/// One copy can own the system clipboard at a time. Only an opaque ID and an
/// unconfirmed attempt's start time are persisted; the app never probes the clipboard.
@MainActor
public final class VaultCopyRecovery: ObservableObject {
    public static let application = VaultCopyRecovery(
        file: URL.applicationSupportDirectory.appending(path: "Symaira Brain/vault-copy-recovery.json"),
        legacyID: UserDefaults.standard.string(forKey: "vaultOutstandingCopyID")
    )

    private struct Stored: Codable {
        var copyID: String?
        var inFlightAt: Date?
    }

    @Published public private(set) var hasUnconfirmedCopy: Bool
    private let save: (Stored) throws -> Void
    private let wallNow: () -> Date
    private let launchID: String?
    private var stored: Stored
    private var copying = false
    private var recoveredOnLaunch = false
    private var deadlineTask: Task<Void, Never>?

    public convenience init() { self.init(storedID: nil) { _ in } }

    convenience init(storedID: String?, wallNow: @escaping () -> Date = { Date() }, saveID: @escaping (String?) -> Void) {
        self.init(stored: Stored(copyID: storedID), wallNow: wallNow) { saveID($0.copyID) }
    }

    convenience init(file: URL, legacyID: String? = nil, wallNow: @escaping () -> Date = { Date() }) {
        let loaded = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        self.init(stored: loaded ?? Stored(copyID: legacyID), wallNow: wallNow) { stored in
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Synchronous atomic replacement survives force-stop of the app.
            // Replacing the marker with the ID must be one transaction.
            try JSONEncoder().encode(stored).write(to: file, options: .atomic)
        }
    }

    private init(stored: Stored, wallNow: @escaping () -> Date, save: @escaping (Stored) throws -> Void) {
        var validated = stored
        validated.copyID = stored.copyID.flatMap { VaultValueClient.validCopyID($0) ? $0 : nil }
        self.stored = validated
        launchID = validated.copyID
        hasUnconfirmedCopy = validated.inFlightAt != nil
        self.wallNow = wallNow
        self.save = save
    }

    public func dismissUnconfirmedCopyNotice() { hasUnconfirmedCopy = false }

    public func recoverOnLaunch(using client: any VaultClipboardOperating) async {
        guard !recoveredOnLaunch else { return }
        recoveredOnLaunch = true
        // An ID-less clear targets the newest Vault record, which might be
        // a different copy. An interrupted copy without its ID only warns.
        guard let launchID else { return }
        await clear(launchID, using: client)
    }

    func beginCopy() throws {
        guard !copying else { throw VaultValueError.cli(code: "copy_in_progress", exitCode: 1) }
        var next = stored
        next.inFlightAt = wallNow()
        do { try save(next) } catch { throw VaultValueError.cli(code: "copy_recovery_unavailable", exitCode: 1) }
        stored = next
        copying = true
    }

    func finishCopy() { copying = false }

    func record(_ receipt: VaultCopyReceipt, using client: any VaultClipboardOperating) {
        guard VaultValueClient.validCopyID(receipt.copyID) else { return }
        stored.copyID = receipt.copyID
        var next = stored
        next.inFlightAt = nil
        // Keep the on-disk marker if its replacement fails. We still know
        // the ID in this process and can arrange its usual deadline fallback.
        if (try? save(next)) != nil {
            stored = next
            hasUnconfirmedCopy = false
        }
        deadlineTask?.cancel()
        deadlineTask = nil
        // Vault normally schedules and owns this. If spawning its clearer
        // failed, issue only the same guarded state command at the deadline.
        if !receipt.clearerStarted {
            let delay = fallbackDelay(for: receipt)
            deadlineTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                await self?.clear(receipt.copyID, using: client)
            }
        }
    }

    func fallbackDelay(for receipt: VaultCopyReceipt) -> Double {
        min(30, max(0, receipt.expiresAt.timeIntervalSince(wallNow())))
    }

    private func clear(_ expectedID: String, using client: any VaultClipboardOperating) async {
        guard stored.copyID == expectedID else { return }
        do {
            _ = try await client.clipboardClear(copyID: expectedID, profile: nil)
        } catch VaultValueError.cli(code: "copy_not_found", exitCode: 2) {
            // The ledger no longer owns this ID; there is no safe clear left.
        } catch {
            // Do not retry automatically in this process. Keep the ID for a
            // subsequent launch; neither this path nor quit touches the pasteboard.
            return
        }
        guard stored.copyID == expectedID else { return }
        var next = stored
        next.copyID = nil
        if (try? save(next)) != nil { stored = next }
    }
}
#endif