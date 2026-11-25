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

/// Keep only the opaque receipt ID and interrupted-attempt metadata. Only
/// Vault checks ownership or touches clipboard contents.
@MainActor
public final class VaultCopyRecovery: ObservableObject {
    public static let application = VaultCopyRecovery(
        file: URL.applicationSupportDirectory.appending(path: "Symaira Brain/vault-copy-recovery.json"),
        legacyID: UserDefaults.standard.string(forKey: "vaultOutstandingCopyID")
    )

    private struct Stored: Codable {
        var copyID: String?
        var inFlightAt: Date?
        var recoveryToken: String?
        var retriedNotFound: Bool?

        mutating func removeMarker() {
            inFlightAt = nil
            recoveryToken = nil
            retriedNotFound = nil
        }
    }

    @Published public private(set) var hasUnconfirmedCopy: Bool
    private let save: (Stored) throws -> Void
    private let wallNow: () -> Date
    private let launchID: String?
    private var launchToken: String?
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
            try Self.savePrivately(JSONEncoder().encode(stored), to: file)
        }
    }

    private init(stored: Stored, wallNow: @escaping () -> Date, save: @escaping (Stored) throws -> Void) {
        var validated = stored
        validated.copyID = stored.copyID.flatMap { VaultValueClient.validCopyID($0) ? $0 : nil }
        validated.recoveryToken = stored.inFlightAt == nil ? nil : stored.recoveryToken.flatMap {
            VaultValueClient.validRecoveryToken($0) ? $0 : nil
        }
        self.stored = validated
        launchID = validated.copyID
        launchToken = validated.recoveryToken
        hasUnconfirmedCopy = validated.inFlightAt != nil && validated.recoveryToken == nil
        self.wallNow = wallNow
        self.save = save
    }

    public func dismissUnconfirmedCopyNotice() { hasUnconfirmedCopy = false }

    public func recoverOnLaunch(using client: any VaultClipboardOperating,
                                handshake: VaultAccessHandshake = VaultAccessHandshake()) async {
        guard !recoveredOnLaunch else { return }
        recoveredOnLaunch = true
        if let launchToken {
            // It belongs to the incomplete attempt, not to any older receipt
            // that may also be present. Never substitute a newest-record query.
            defer { self.launchToken = nil }
            guard await handshake.supportsClipboardRecoveryToken(profile: nil) else {
                hasUnconfirmedCopy = true
                return
            }
            await recoverAttempt(launchToken, using: client)
        } else if let launchID {
            await clear(launchID, using: client)
        }
    }

    private func recoverAttempt(_ token: String, using client: any VaultClipboardOperating) async {
        do {
            let outcome = try await client.clipboardClear(recoveryToken: token, profile: nil)
            var next = stored
            // The old process may still be registering a copy, so a fresh
            // miss earns one more launch, not a retry in this process.
            if outcome == .notFound, next.retriedNotFound != true, let startedAt = next.inFlightAt,
               wallNow().timeIntervalSince(startedAt) < VaultBoundValueRunner.launchDeadlineSeconds {
                next.retriedNotFound = true
            } else {
                next.removeMarker()
            }
            // If the disk write fails, a later launch can replay the exact
            // same query. It does not make this launch's outcome uncertain.
            if (try? save(next)) != nil { stored = next }
            hasUnconfirmedCopy = false
        } catch {
            // I/O errors and untrusted responses can never settle a marker.
            // Neither errors nor token-bearing argv enter the UI or logs.
            hasUnconfirmedCopy = true
        }
    }

    func beginCopy(supportsRecoveryToken: Bool) throws -> String? {
        guard !copying, launchToken == nil else { throw VaultValueError.cli(code: "copy_in_progress", exitCode: 1) }
        var next = stored
        next.inFlightAt = wallNow()
        next.retriedNotFound = nil
        do {
            next.recoveryToken = supportsRecoveryToken ? try Self.makeRecoveryToken() : nil
            try save(next)
        } catch {
            throw VaultValueError.cli(code: "copy_recovery_unavailable", exitCode: 1)
        }
        stored = next
        copying = true
        return next.recoveryToken
    }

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

    func finishCopy() { copying = false }

    func record(_ receipt: VaultCopyReceipt, using client: any VaultClipboardOperating) {
        guard VaultValueClient.validCopyID(receipt.copyID) else { return }
        stored.copyID = receipt.copyID
        let next = Stored(copyID: receipt.copyID)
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