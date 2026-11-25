import Foundation
import Synchronization
import Testing
@testable import SymBrainCore
import SymairaCLIRunner

/// Tests for the shared module view model skeleton (#238).
///
/// Verifies that `clearError()` and `report(_:)` — provided by
/// `ModuleViewModelProtocol` — behave consistently across all three
/// module view models.
@MainActor
struct ModuleViewModelSkeletonTests {

    // MARK: - clearError()

    @Test func memoryViewModelClearErrorResetsAllState() async {
        let vm = MemoryViewModel()
        vm.errorMessage = "oops"
        vm.errorDetail = "detail"
        vm.isBinaryNotFound = true
        vm.statusMessage = "saved"

        vm.clearError()

        #expect(vm.errorMessage == nil)
        #expect(vm.errorDetail == nil)
        #expect(vm.isBinaryNotFound == false)
        // statusMessage is NOT part of clearError — it persists.
        #expect(vm.statusMessage == "saved")
    }

    @Test func vaultViewModelClearErrorResetsAllState() async {
        let vm = VaultViewModel()
        vm.errorMessage = "oops"
        vm.errorDetail = "detail"
        vm.isBinaryNotFound = true
        vm.statusMessage = "unlocked"

        vm.clearError()

        #expect(vm.errorMessage == nil)
        #expect(vm.errorDetail == nil)
        #expect(vm.isBinaryNotFound == false)
        #expect(vm.statusMessage == "unlocked")
    }

    @Test func skillsViewModelClearErrorResetsAllState() async {
        let vm = SkillsViewModel()
        vm.errorMessage = "oops"
        vm.errorDetail = "detail"
        vm.isBinaryNotFound = true
        vm.statusMessage = "synced"

        vm.clearError()

        #expect(vm.errorMessage == nil)
        #expect(vm.errorDetail == nil)
        #expect(vm.isBinaryNotFound == false)
        #expect(vm.statusMessage == "synced")
    }

    // MARK: - report(_:)

    @Test func reportGenericErrorUsesSafeMessageWithoutDetail() async {
        let vm = MemoryViewModel()
        let error = NSError(domain: "test", code: 42, userInfo: [
            NSLocalizedDescriptionKey: "something broke at /Users/daniel/private/token.json"
        ])

        vm.report(error)

        #expect(vm.errorMessage == "Something went wrong. Please try again or check the CLI logs for details.")
        #expect(vm.errorDetail == nil)
        #expect(!vm.errorMessage!.contains("/Users/"))
        #expect(vm.isBinaryNotFound == false)
    }

    @Test func reportBinaryNotFoundSetsFlag() async {
        let vm = MemoryViewModel()
        let error = CLIRunnerError.binaryNotFound(tool: "symmemory")

        vm.report(error)

        #expect(vm.isBinaryNotFound == true)
        #expect(vm.errorMessage != nil)
        // The CLIErrorFormatter message mentions the tool name.
        #expect(vm.errorMessage!.contains("symmemory"))
    }

    @Test func vaultReportBinaryNotFoundSetsFlag() async {
        let vm = VaultViewModel()
        let error = CLIRunnerError.binaryNotFound(tool: "symvault")

        vm.report(error)

        // This was the missing branch in VaultViewModel's old report().
        #expect(vm.isBinaryNotFound == true)
        #expect(vm.errorMessage != nil)
        #expect(vm.errorMessage!.contains("symvault"))
    }

    @Test func skillsReportBinaryNotFoundSetsFlag() async {
        let vm = SkillsViewModel()
        let error = CLIRunnerError.binaryNotFound(tool: "symskills")

        vm.report(error)

        #expect(vm.isBinaryNotFound == true)
        #expect(vm.errorMessage != nil)
        #expect(vm.errorMessage!.contains("symskills"))
    }

    @Test func reportExecutionFailedSetsSafeMessageWithoutDetail() async {
        let vm = SkillsViewModel()
        let error = CLIRunnerError.executionFailed(code: 1, fullStderr: "bad input token=super-secret-token")

        vm.report(error)

        #expect(vm.errorMessage != nil)
        #expect(vm.errorDetail == nil)
        #expect(!vm.errorMessage!.contains("super-secret-token"))
        #expect(vm.isBinaryNotFound == false)
    }

    // MARK: - clearError after report

    @Test func clearErrorAfterReportResetsEverything() async {
        let vm = SkillsViewModel()
        vm.report(CLIRunnerError.binaryNotFound(tool: "symskills"))

        #expect(vm.isBinaryNotFound == true)
        #expect(vm.errorMessage != nil)

        vm.clearError()

        #expect(vm.errorMessage == nil)
        #expect(vm.errorDetail == nil)
        #expect(vm.isBinaryNotFound == false)
    }
}

#if os(macOS)
private struct StubVaultClient: VaultClientProtocol {
    let result: VaultEntryDetail
    var isInstalled: Bool { true }
    func availability(profile: String?) async -> VaultAvailability { .ready }
    func version(profile: String?) async throws -> String { "test" }
    func unlock(passphrase: String, ttl: String, profile: String?) async throws {}
    func lock(profile: String?) async throws {}
    func list(profile: String?) async throws -> [VaultEntrySummary] { [] }
    func searchPaths(query: String, profile: String?) async throws -> [VaultEntrySummary] { [] }
    func fields(path: String, profile: String?) async throws -> VaultEntryDetail { result }
    func create(path: String, value: String, profile: String?) async throws -> VaultCreateConfirmation {
        VaultCreateConfirmation(submittedPath: path, confirmedPath: path, confirmedFieldCount: result.fieldCount)
    }
    func delete(path: String, profile: String?) async throws -> VaultDeleteConfirmation {
        VaultDeleteConfirmation(submittedPath: path, confirmedPath: path, confirmedAbsent: true)
    }
    func generatePassword(length: Int, symbols: Bool, profile: String?) async throws -> String { "generated-fixture" }
    func intakePreview(files: [URL], profile: String?) async throws -> VaultIntakeResponse { VaultIntakeResponse(importID: nil, results: []) }
    func intakeStage(files: [URL], ocrTexts: [URL: URL], moveToTrash: Bool, profile: String?) async throws -> VaultIntakeResponse { VaultIntakeResponse(importID: "fixture", results: []) }
    func intakeReviewBatches(profile: String?) async throws -> [String] { ["fixture"] }
    func intakePromote(importID: String, overwrite: Bool, profile: String?) async throws {}
}

/// Answers the D1 handshake with a fixed decision.
private struct StubHandshake: VaultAccessChecking {
    let access: VaultValueAccess
    init(_ access: VaultValueAccess = .enabled(
        VaultAccessStatus(
            schemaVersion: 1, valueGate: "required", approvalMethod: "touch_id",
            approvalAvailable: true, capabilities: VaultAccessCapability.required,
            hardeningState: "unavailable"
        )
    )) {
        self.access = access
    }
    func perform(profile: String?) async -> VaultValueAccess { access }
}

/// Counts the handshake calls so "after any update" is observable.
private final class CountingHandshake: VaultAccessChecking, Sendable {
    private let calls = Mutex<Int>(0)
    private let access: VaultValueAccess

    init(_ access: VaultValueAccess = .disabled(.statusUnreadable)) {
        self.access = access
    }

    var count: Int { calls.withLock { $0 } }

    func perform(profile: String?) async -> VaultValueAccess {
        calls.withLock { $0 += 1 }
        return access
    }
}

@MainActor
private final class ControlledVaultClient: VaultClientProtocol {
    var isInstalled = true
    var pending: [(path: String, continuation: CheckedContinuation<VaultEntryDetail, Never>)] = []

    func availability(profile: String?) async -> VaultAvailability { .ready }
    func version(profile: String?) async throws -> String { "test" }
    func unlock(passphrase: String, ttl: String, profile: String?) async throws {}
    func lock(profile: String?) async throws {}
    func list(profile: String?) async throws -> [VaultEntrySummary] { [] }
    func searchPaths(query: String, profile: String?) async throws -> [VaultEntrySummary] { [] }

    func fields(path: String, profile: String?) async throws -> VaultEntryDetail {
        await withCheckedContinuation { continuation in
            pending.append((path, continuation))
        }
    }

    func create(path: String, value: String, profile: String?) async throws -> VaultCreateConfirmation {
        VaultCreateConfirmation(submittedPath: path, confirmedPath: path, confirmedFieldCount: 1)
    }
    func delete(path: String, profile: String?) async throws -> VaultDeleteConfirmation {
        VaultDeleteConfirmation(submittedPath: path, confirmedPath: path, confirmedAbsent: true)
    }
    func generatePassword(length: Int, symbols: Bool, profile: String?) async throws -> String { "generated-fixture" }
    func intakePreview(files: [URL], profile: String?) async throws -> VaultIntakeResponse { VaultIntakeResponse(importID: nil, results: []) }
    func intakeStage(files: [URL], ocrTexts: [URL: URL], moveToTrash: Bool, profile: String?) async throws -> VaultIntakeResponse { VaultIntakeResponse(importID: "fixture", results: []) }
    func intakeReviewBatches(profile: String?) async throws -> [String] { ["fixture"] }
    func intakePromote(importID: String, overwrite: Bool, profile: String?) async throws {}

    func resolve(path: String, detail: VaultEntryDetail) {
        guard let index = pending.firstIndex(where: { $0.path == path }) else { return }
        pending.remove(at: index).continuation.resume(returning: detail)
    }
}

private actor ManualSleeper {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    func sleep(_ duration: Duration) async throws {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            let pending = arrivals
            arrivals = []
            pending.forEach { $0.resume() }
        }
    }

    /// Suspends until a sleeper is registered. Without this a test can call
    /// `resumeNext()` before the production task reached `sleep`, which then
    /// silently resumes nothing.
    func waitForSleeper() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func resumeNext() async {
        await waitForSleeper()
        waiters.removeFirst().resume()
    }
}

/// Yields to the main actor until `condition` holds or `timeout` elapses. The
/// condition, not a fixed number of scheduler turns, decides when a resumed
/// task has finished, so slow CI machines cannot make the outcome flaky.
@MainActor
func waitUntil(timeout: Duration = .seconds(10), _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        await Task.yield()
    }
    return true
}

@MainActor
extension ModuleViewModelSkeletonTests {
    @Test func createEntryClearsCompleteDraftAfterSuccessfulCreate() async {
        let vm = VaultViewModel(
            client: StubVaultClient(result: VaultEntryDetail(path: "work/new", version: "v1", fieldCount: 2, fields: [])),
            handshake: StubHandshake()
        )
        vm.availability = .ready
        vm.createPath = "work/new"
        vm.createValue = "do-not-retain"
        vm.createType = "basic_auth"
        vm.createUsername = "alice"
        vm.createURL = "https://example.invalid"
        vm.createNotes = "fixture note"
        vm.createUsageHint = "fixture hint"
        vm.createAutoRotate = true
        vm.createExpiresAt = "2030-01-01T00:00:00Z"
        vm.createTOTPSecret = "totp-fixture"
        vm.createTOTPIssuer = "Example"
        vm.createTOTPAccount = "alice@example.invalid"

        await vm.createEntry()

        #expect(vm.createPath.isEmpty)
        #expect(vm.createValue.isEmpty)
        #expect(vm.createType == "password")
        #expect(vm.createUsername.isEmpty)
        #expect(vm.createURL.isEmpty)
        #expect(vm.createNotes.isEmpty)
        #expect(vm.createUsageHint.isEmpty)
        #expect(vm.createAutoRotate == false)
        #expect(vm.createExpiresAt.isEmpty)
        #expect(vm.createTOTPSecret.isEmpty)
        #expect(vm.createTOTPIssuer.isEmpty)
        #expect(vm.createTOTPAccount.isEmpty)
        #expect(vm.createConfirmation?.submittedPath == "work/new")
        #expect(vm.createConfirmation?.confirmedFieldCount == 2)
    }

@Test func theCapabilityCheckRunsOnLoadAndAgainAfterAnUpdate() async {
        let handshake = CountingHandshake()
        let vm = VaultViewModel(
            client: StubVaultClient(result: VaultEntryDetail(path: "work/delete", version: "v1", fieldCount: 0, fields: [])),
            handshake: handshake
        )
        await vm.refresh()
        #expect(handshake.count == 1)
        #expect(vm.valueControlsAvailable == false)

        await vm.deleteEntry(path: "work/delete")
        #expect(handshake.count == 2)
    }

    @Test func deleteEntryClearsSelectionAfterConfirmedAbsence() async {
        let vm = VaultViewModel(
            client: StubVaultClient(result: VaultEntryDetail(path: "work/delete", version: "v1", fieldCount: 0, fields: [])),
            handshake: StubHandshake()
        )
        vm.availability = .ready
        vm.selectedPath = "work/delete"
        await vm.deleteEntry(path: "work/delete")
        #expect(vm.selectedPath == nil)
        #expect(vm.deleteConfirmation?.confirmedAbsent == true)
    }

    @Test func selectLoadsTheMetadataProjectionAndDropsAStaleAnswer() async {
        let client = ControlledVaultClient()
        let first = VaultEntryDetail(
            path: "work/first", version: "v1", fieldCount: 1,
            fields: [VaultFieldDescriptor(name: "password", kind: "string", revealable: true)]
        )
        let vm = VaultViewModel(client: client, handshake: StubHandshake())
        vm.availability = .ready

        let firstSelection = Task { await vm.select(path: first.path) }
        for _ in 0..<100 {
            if client.pending.map(\.path) == [first.path] { break }
            await Task.yield()
        }
        #expect(client.pending.map(\.path) == [first.path])

        // Selecting another entry supersedes the pending metadata read.
        let second = VaultEntryDetail(
            path: "work/second", version: "v2", fieldCount: 0, fields: []
        )
        let secondSelection = Task { await vm.select(path: second.path) }
        for _ in 0..<100 {
            if client.pending.count == 2 { break }
            await Task.yield()
        }
        client.resolve(path: first.path, detail: first)
        client.resolve(path: second.path, detail: second)
        await firstSelection.value
        await secondSelection.value

        #expect(vm.selectedPath == "work/second")
        #expect(vm.detail == second)
    }

    @Test func relockDropsTheMetadataDetail() async {
        let detail = VaultEntryDetail(path: "work/first", version: "v1", fieldCount: 0, fields: [])
        let client = ControlledVaultClient()
        let vm = VaultViewModel(client: client, handshake: StubHandshake())
        vm.availability = .ready

        let selection = Task { await vm.select(path: detail.path) }
        for _ in 0..<100 {
            if client.pending.map(\.path) == [detail.path] { break }
            await Task.yield()
        }
        vm.availability = .locked
        client.resolve(path: detail.path, detail: detail)
        await selection.value

        #expect(vm.detail == nil)
    }


    @Test func vaultClientSubprocessRejectsMultilineBeforeDispatch() async throws {
        let dir = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("invoked")
        let script = "#!/bin/sh\ntouch \"\(marker.path)\"\n"
        let binary = try scriptedVaultBinary(script, in: dir)
        let client = scriptedVaultClient(binary)
        for value in ["line-one\nline-two", "line-one\rline-two", "line-one\r\nline-two"] {
            await #expect(throws: CLIRunnerError.self) {
                _ = try await client.create(path: "work/item", value: value)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }


    @Test func vaultClientCreateRejectsCRLFCRAndLFBeforeDispatch() async throws {
        let dir = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("invoked")
        let script = "#!/bin/sh\ntouch \"\(marker.path)\"\ncase \"$3\" in add) cat >/dev/null; exit 0;; access) printf '%s' '{\"schema_version\":1,\"path\":\"work/item\",\"version\":\"v1\",\"field_count\":1,\"fields\":[{\"name\":\"password\",\"kind\":\"string\",\"revealable\":true}]}'; exit 0;; esac\nexit 1\n"
        let binary = try scriptedVaultBinary(script, in: dir)
        let client = scriptedVaultClient(binary)

        // Mutation-negative control: this fixture reliably marks a dispatched command.
        _ = try await client.create(path: "work/item", value: "control")
        #expect(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: marker)

        for value in ["line-one\r\nline-two", "line-one\rline-two", "line-one\nline-two"] {
            do {
                _ = try await client.create(path: "work/item", value: value)
                Issue.record("create accepted a multiline secret")
            } catch let error as CLIRunnerError {
                if case .invalidJSON(let description) = error {
                    #expect(description == "multiline secret values are not supported")
                } else {
                    Issue.record("create returned the wrong CLIRunnerError: \(error)")
                }
            } catch {
                Issue.record("create returned a non-CLI error: \(error)")
            }
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
    }

}

#endif

#if os(macOS)

@Test func vaultClientRejectsMultipleOCRInputsBeforeDispatch() async {
    let client = VaultClient(pin: VaultBinaryPin(candidates: ["/definitely/not/here/symvault"]))
    let first = URL(fileURLWithPath: "/tmp/ocr-one.txt")
    let second = URL(fileURLWithPath: "/tmp/ocr-two.txt")
    do {
        _ = try await client.intakeStage(files: [URL(fileURLWithPath: "/tmp/source.png")], ocrTexts: [first: first, second: second])
        Issue.record("accepted multiple OCR inputs")
    } catch let error as CLIRunnerError {
        guard case .invalidJSON(let description) = error else {
            Issue.record("wrong error for multiple OCR inputs: \(error)")
            return
        }
        #expect(description == "symvault intake accepts one --ocr-text file per invocation")
    } catch {
        Issue.record("wrong error type for multiple OCR inputs: \(error)")
    }
}


@Test func vaultClientCreateUsesMetadataAndOrderedTOTPStdinAndRejectsPaymentCreation() async throws {
    let dir = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let argsFile = dir.appendingPathComponent("args")
    let stdinFile = dir.appendingPathComponent("stdin")
    let marker = dir.appendingPathComponent("payment-invoked")
    let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"\(argsFile.path)\"\nif [ \"$3\" = add ]; then cat > \"\(stdinFile.path)\"; exit 0; fi\nif [ \"$3\" = access ] && [ \"$4\" = fields ]; then printf '%s' '{\"schema_version\":1,\"path\":\"work/basic\",\"version\":\"v1\",\"field_count\":2,\"fields\":[{\"name\":\"basic_auth\",\"kind\":\"string\",\"revealable\":true},{\"name\":\"username\",\"kind\":\"string\",\"revealable\":true}]}'; exit 0; fi\ntouch \"\(marker.path)\"; exit 1\n"
    let binary = try scriptedVaultBinary(script, in: dir)
    let client = scriptedVaultClient(binary)
    let secret = String(repeating: "s", count: 19)
    let totp = String(repeating: "t", count: 16)

    let confirmation = try await client.create(draft: VaultCredentialDraft(
        path: "work/basic", type: "basic_auth", secret: secret, username: "alice",
        url: "https://example.invalid", notes: "fixture notes", usageHint: "fixture hint",
        autoRotate: true, expiresAt: "2030-01-01T00:00:00Z", totpSecret: totp,
        totpIssuer: "Example", totpAccount: "alice@example.invalid"))
    #expect(confirmation.confirmedPath == "work/basic")

    let args = try String(contentsOf: argsFile).split(separator: "\n").map(String.init)
    #expect(Array(args.prefix(23)) == [
        "--color", "never", "add", "work/basic", "--stdin-value", "--type", "basic_auth",
        "--username", "alice", "--url", "https://example.invalid", "--notes", "fixture notes",
        "--usage-hint", "fixture hint", "--expires-at", "2030-01-01T00:00:00Z", "--auto-rotate",
        "--stdin-totp-secret", "--totp-issuer", "Example", "--totp-account", "alice@example.invalid"
    ])
    let stdin = try Data(contentsOf: stdinFile)
    let records = stdin.split(separator: 0x0A, omittingEmptySubsequences: false)
    #expect(records.count == 3)
    #expect(records[0].count == 19)
    #expect(records[1].count == 16)
    #expect(records[2].isEmpty)

    do {
        _ = try await client.create(draft: VaultCredentialDraft(path: "work/payment", type: "payment", secret: secret))
        Issue.record("payment creation was accepted")
    } catch let error as CLIRunnerError {
        guard case .invalidJSON(let description) = error else {
            Issue.record("payment creation returned the wrong error: \(error)")
            return
        }
        #expect(description == "invalid credential path or type")
    } catch {
        Issue.record("payment creation returned a non-CLI error: \(error)")
    }
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@MainActor
@Test func approvalReviewBindsSnapshotAndRejectsStaleOrCancelledSelection() async {
    let vm = VaultViewModel(
        client: StubVaultClient(result: VaultEntryDetail(path: "x", version: "v1", fieldCount: 0, fields: [])),
        handshake: StubHandshake()
    )
    vm.availability = .ready
    let request = VaultApprovalRequest(id: "apr-1", agentName: "agent", path: "work/file", write: true, reason: "needs approval", createdAt: "2030-01-01T00:00:00Z", expiresAt: "2099-01-01T00:00:00Z", status: "pending")
    vm.approvalRequests = [request]
    vm.reviewApproval(request)
    #expect(vm.approvalSnapshot?.request.id == "apr-1")
    vm.cancelApprovalReview()
    #expect(vm.approvalSnapshot == nil)
    let expired = VaultApprovalRequest(id: "apr-2", agentName: "agent", path: "work/expired", write: true, reason: "expired", createdAt: "2030-01-01T00:00:00Z", expiresAt: "2000-01-01T00:00:00Z", status: "pending")
    vm.approvalRequests = [expired]
    vm.reviewApproval(expired)
    #expect(vm.approvalSnapshot == nil)
    #expect(vm.errorMessage == "That approval request is stale or expired.")
}

@MainActor
private final class DelayedApprovalClient: VaultClientProtocol {
    var isInstalled = true
    var requests: [VaultApprovalRequest] = []
    var listCallCount = 0
    var decideCallCount = 0
    var listWaiter: CheckedContinuation<[VaultApprovalRequest], Never>?
    var blockList = false
    var immediateDecision: VaultApprovalOutcome?
    var blockDecision = false
    var decisionWaiter: CheckedContinuation<VaultApprovalOutcome, Never>?

    func availability(profile: String?) async -> VaultAvailability { .ready }
    func version(profile: String?) async throws -> String { "test" }
    func unlock(passphrase: String, ttl: String, profile: String?) async throws {}
    func lock(profile: String?) async throws {}
    func list(profile: String?) async throws -> [VaultEntrySummary] { [] }
    func searchPaths(query: String, profile: String?) async throws -> [VaultEntrySummary] { [] }
    func fields(path: String, profile: String?) async throws -> VaultEntryDetail {
        VaultEntryDetail(path: path, version: "v1", fieldCount: 0, fields: [])
    }
    func create(path: String, value: String, profile: String?) async throws -> VaultCreateConfirmation { VaultCreateConfirmation(submittedPath: path, confirmedPath: path, confirmedFieldCount: 0) }
    func delete(path: String, profile: String?) async throws -> VaultDeleteConfirmation { VaultDeleteConfirmation(submittedPath: path, confirmedPath: path, confirmedAbsent: true) }
    func generatePassword(length: Int, symbols: Bool, profile: String?) async throws -> String { "generated" }
    func intakePreview(files: [URL], profile: String?) async throws -> VaultIntakeResponse { VaultIntakeResponse(importID: nil, results: []) }
    func intakeStage(files: [URL], ocrTexts: [URL: URL], moveToTrash: Bool, profile: String?) async throws -> VaultIntakeResponse { VaultIntakeResponse(importID: nil, results: []) }
    func intakeReviewBatches(profile: String?) async throws -> [String] { [] }
    func intakePromote(importID: String, overwrite: Bool, profile: String?) async throws {}
    func approvalList(profile: String?) async throws -> [VaultApprovalRequest] {
        listCallCount += 1
        if blockList { return await withCheckedContinuation { listWaiter = $0 } }
        return requests
    }
    func approvalDecide(id: String, approve: Bool, profile: String?) async throws -> VaultApprovalOutcome {
        decideCallCount += 1
        if blockDecision {
            return await withCheckedContinuation { decisionWaiter = $0 }
        }
        return immediateDecision ?? VaultApprovalOutcome(id: id, status: approve ? "approved" : "denied", decidedAt: nil)
    }
    func releaseList() {
        listWaiter?.resume(returning: requests); listWaiter = nil
    }
    func releaseDecision(id: String, approve: Bool) {
        decisionWaiter?.resume(returning: immediateDecision ?? VaultApprovalOutcome(id: id, status: approve ? "approved" : "denied", decidedAt: nil)); decisionWaiter = nil
    }
}

@MainActor
@Test func approvalDecisionCannotPublishAfterCancelAndUsesFreshList() async {
    let request = VaultApprovalRequest(id: "apr-0123456789ab", agentName: "agent", path: "work/file", write: false, reason: "read", createdAt: "2030-01-01T00:00:00Z", expiresAt: "2099-01-01T00:00:00Z", status: "pending")
    let client = DelayedApprovalClient(); client.requests = [request]; client.blockList = true
    let vm = VaultViewModel(client: client); vm.approvalRequests = [request]; vm.reviewApproval(request)
    let task = Task { await vm.decideReviewedApproval(approve: true) }
    await Task.yield()
    vm.cancelApprovalReview()
    client.releaseList()
    await task.value
    #expect(client.listCallCount == 1)
    #expect(client.decideCallCount == 0)
    #expect(vm.approvalOutcome == nil)
}

@MainActor
@Test func approvalDecisionPublishesOnlyMatchingCurrentOutcome() async {
    let request = VaultApprovalRequest(id: "apr-0123456789ab", agentName: "agent", path: "work/file", write: true, reason: "write", createdAt: "2030-01-01T00:00:00Z", expiresAt: "2099-01-01T00:00:00Z", status: "pending")
    let client = DelayedApprovalClient(); client.requests = [request]
    client.immediateDecision = VaultApprovalOutcome(id: request.id, status: "approved", decidedAt: "2099-01-01T00:00:00Z")
    let vm = VaultViewModel(client: client); vm.approvalRequests = [request]; vm.reviewApproval(request)
    await vm.decideReviewedApproval(approve: true)
    #expect(client.listCallCount == 1)
    #expect(client.decideCallCount == 1)
    #expect(vm.approvalOutcome?.id == request.id)
    #expect(vm.approvalRequests.isEmpty)
}

@Test func approvalDecisionPassesJSONFlagToTextByDefaultService() async throws {
    let dir = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let argsFile = dir.appendingPathComponent("args")
    let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"\(argsFile.path)\"\ncase \"$*\" in *'--output json'*) printf '%s' '{\"outcome\":{\"id\":\"apr-0123456789ab\",\"status\":\"approved\"}}' ;; *) printf 'Approval request apr-0123456789ab approved.' ;; esac\n"
    let binary = try scriptedVaultBinary(script, in: dir)
    let client = scriptedVaultClient(binary)
    let outcome = try await client.approvalDecide(id: "apr-0123456789ab", approve: true)
    #expect(outcome.id == "apr-0123456789ab")
    #expect(outcome.status == "approved")
    let args = try String(contentsOf: argsFile)
    #expect(args.contains("--output\njson"))
}


@MainActor
@Test func approvalDecisionCannotPublishAfterSelectingDifferentRequest() async {
    let first = VaultApprovalRequest(id: "apr-0123456789ab", agentName: "agent", path: "work/one", write: true, reason: "write", createdAt: "2030-01-01T00:00:00Z", expiresAt: "2099-01-01T00:00:00Z", status: "pending")
    let second = VaultApprovalRequest(id: "apr-fedcba987654", agentName: "agent", path: "work/two", write: false, reason: "read", createdAt: "2030-01-01T00:00:00Z", expiresAt: "2099-01-01T00:00:00Z", status: "pending")
    let client = DelayedApprovalClient(); client.requests = [first, second]; client.blockDecision = true
    let vm = VaultViewModel(client: client); vm.approvalRequests = [first, second]; vm.reviewApproval(first)
    let task = Task { await vm.decideReviewedApproval(approve: true) }
    for _ in 0..<100 { if client.decideCallCount == 1 { break }; await Task.yield() }
    vm.reviewApproval(second)
    client.releaseDecision(id: first.id, approve: true)
    await task.value
    #expect(vm.approvalSnapshot?.request.id == second.id)
    #expect(vm.approvalOutcome == nil)
}

@MainActor
@Test func approvalDecisionCannotPublishAfterRelock() async {
    let request = VaultApprovalRequest(id: "apr-0123456789ab", agentName: "agent", path: "work/one", write: true, reason: "write", createdAt: "2030-01-01T00:00:00Z", expiresAt: "2099-01-01T00:00:00Z", status: "pending")
    let client = DelayedApprovalClient(); client.requests = [request]; client.blockDecision = true
    let vm = VaultViewModel(client: client); vm.availability = .ready; vm.approvalRequests = [request]; vm.reviewApproval(request)
    let task = Task { await vm.decideReviewedApproval(approve: true) }
    for _ in 0..<100 { if client.decideCallCount == 1 { break }; await Task.yield() }
    await vm.lock()
    client.releaseDecision(id: request.id, approve: true)
    await task.value
    #expect(vm.approvalOutcome == nil)
    #expect(vm.approvalSnapshot == nil)
    #expect(vm.approvalRequests.isEmpty)
}

@MainActor
@Test func relockClearsApprovalLoadingSpinnerEvenWhenListIsCancelled() async {
    let client = DelayedApprovalClient(); client.blockList = true
    let vm = VaultViewModel(client: client); vm.availability = .ready
    let load = Task { await vm.loadApprovals() }
    for _ in 0..<100 { if vm.isLoadingApprovals { break }; await Task.yield() }
    #expect(vm.isLoadingApprovals)
    await vm.lock()
    #expect(vm.isLoadingApprovals == false)
    client.releaseList()
    await load.value
    #expect(vm.isLoadingApprovals == false)
}


#endif
