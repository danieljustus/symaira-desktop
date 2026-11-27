// ModuleViewModels — view models for the embedded Memory and Vault modules.

#if os(macOS)
import AppKit
import CryptoKit
import Foundation
import SymairaCLIRunner

// MARK: - Runtime availability (Memory / Skills)

/// Unified runtime-state enum for module view models that need a
/// checking / missing / ready / failed lifecycle, matching
/// VaultAvailability's shape but without the vault-specific `.locked` case.
public enum RuntimeAvailability: Sendable, Equatable {
    /// Not determined yet.
    case checking
    /// The CLI binary is not installed.
    case missing
    /// Installed and reachable — commands can run.
    case ready
    /// Installed, but the check itself failed.
    case failed(String)
}

// MARK: - Memory

/// Scope filter for the Memory module. `all` omits the CLI's `-s` flag.
public enum MemoryScopeFilter: String, CaseIterable, Sendable, Identifiable {
    case all
    case global
    case project
    case agent
    case user
    case session

    public var id: String { rawValue }

    public var label: String {
        self == .all ? "All Scopes" : rawValue.capitalized
    }

    /// The value passed to `-s`, or nil when no filter should be applied.
    public var cliValue: String? {
        self == .all ? nil : rawValue
    }
}

@MainActor
public final class MemoryViewModel: ObservableObject, ModuleViewModelProtocol {
    @Published public var memories: [MemoryRecord] = [] {
        didSet {
            if memories.map(\.id) != oldValue.map(\.id) { listGeneration += 1 }
        }
    }
    @Published public var rules: [MemoryRule] = []
    @Published public var queryLog: MemoryQueryLog?
    @Published public var doctorReport: String?
    @Published public var brokerActivity: [AuditEntry] = []

    @Published public var searchText = ""
    @Published public var scope: MemoryScopeFilter = .all
    @Published public var selectedMemoryID: String?

    /// How many memories the store holds for the current scope, before the
    /// list is bounded to `listPageSize`.
    @Published public var totalMemoryCount = 0

    /// Set when the last load was a search that came back with exactly as many
    /// hits as it asked for, so further matches may exist that were not
    /// fetched. The search command reports no total, so the count of hidden
    /// matches is unknowable without another query — only their possibility.
    @Published public var searchMayHaveMoreMatches = false

    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var errorDetail: String?
    @Published public var isBinaryNotFound = false
    @Published public var availability: RuntimeAvailability = .checking
    @Published public var statusMessage: String?

    private let client: MemoryClient
    private let auditReader = AuditLogReader()

    public init(client: MemoryClient = MemoryClient()) {
        self.client = client
    }

    public var isInstalled: Bool { client.isInstalled }

    /// Memory ships inside symbrain, so the only thing that can be missing
    /// is symbrain itself.
    public var homebrewCommand: String { "brew install danieljustus/tap/symaira" }

    public var selectedMemory: MemoryRecord? {
        memories.first { $0.id == selectedMemoryID }
    }

    /// The Memory list renders at most this many rows.
    ///
    /// Past roughly this many variable-height rows AppKit switches the backing
    /// table to *estimated* row heights. Its span cache then adjusts a span
    /// mid-pass, resizes the table from inside that same pass, and re-enters
    /// the cache — which AppKit reports as a reentrant table-delegate
    /// operation and has said it will treat as a fatal assert. Rendering a
    /// bounded page keeps every row measured directly, and also stops a large
    /// store from building hundreds of row views for a pane a few dozen rows
    /// tall.
    public static let listPageSize = 100

    /// How many hits a search asks the CLI for.
    public static let searchResultLimit = 50

    /// Changes every time the list's row set changes (#231).
    ///
    /// #230 bounded the rendered page so mounting the list stops reaching
    /// AppKit's estimated-row-height code through row *volume*. A search
    /// reaches the same code by the other route: SwiftUI's list coordinator
    /// applies a row diff to the already-mounted table, and the span cache
    /// re-enters itself from inside that update. Nothing in the row content
    /// avoids it — uniform heights, a smaller page and a fixed row count were
    /// all measured and none helped, because the trigger is the diff itself.
    ///
    /// The view keys the list on this value, so a changed result set replaces
    /// the table instead of diffing it, taking the clean mount path. Every load
    /// here fetches a complete result set rather than appending a page, so a
    /// changed row set always means a new list rather than a scroll position
    /// worth preserving.
    @Published public private(set) var listGeneration = 0

    /// The first `listPageSize` records — what the list actually renders.
    public static func boundedPage(_ all: [MemoryRecord]) -> [MemoryRecord] {
        Array(all.prefix(listPageSize))
    }

    /// True when the store holds more memories for this scope than the list
    /// is showing.
    public var isMemoryListTruncated: Bool {
        totalMemoryCount > memories.count
    }

    /// What to tell the user under the list when it is not showing everything,
    /// or nil when the list is complete.
    ///
    /// Browsing knows the real total and states it. Searching does not — the
    /// command reports no total — so it only says the results start at the
    /// beginning, rather than inventing a number.
    public var listTruncationNote: String? {
        if isMemoryListTruncated {
            return "Showing \(memories.count) of \(totalMemoryCount) memories. "
                + "Search or pick a scope to narrow the list."
        }
        if searchMayHaveMoreMatches {
            return "Showing the first \(memories.count) matches. "
                + "Refine the search to narrow it."
        }
        return nil
    }

    /// Loads everything the Memory screen shows. Individual sections degrade
    /// on their own so one failing command does not blank the whole screen.
    public func refresh() async {
        isLoading = true
        clearError()
        defer { isLoading = false }

        guard client.isInstalled else {
            isBinaryNotFound = true
            availability = .missing
            errorMessage = "The \u{201C}symaira agents\u{201D} command could not be found. Install it with "
                + "`brew install danieljustus/tap/symaira`."
            return
        }

        availability = .ready
        await loadMemories()
        await loadRules()
        await loadQueryLog()
        await loadActivity()
    }

    public func loadMemories() async {
        clearError()
        do {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if query.isEmpty {
                let all = try await client.list(scope: scope.cliValue)
                totalMemoryCount = all.count
                memories = Self.boundedPage(all)
                searchMayHaveMoreMatches = false
            } else {
                let hits = try await client
                    .search(query: query, scope: scope.cliValue, limit: Self.searchResultLimit)
                    .map(\.memory)
                totalMemoryCount = hits.count
                memories = hits
                searchMayHaveMoreMatches = hits.count == Self.searchResultLimit
            }
            if let selectedMemoryID, !memories.contains(where: { $0.id == selectedMemoryID }) {
                self.selectedMemoryID = nil
            }
        } catch {
            report(error)
        }
    }

    public func loadRules() async {
        do {
            rules = try await client.rules()
        } catch {
            // Non-fatal: rules are one tab of several.
            rules = []
        }
    }

    public func loadQueryLog() async {
        do {
            queryLog = try await client.queryLog(limit: 100)
        } catch {
            queryLog = nil
        }
    }

    /// Reads the symbrain broker audit log and keeps the memory server's calls.
    public func loadActivity() async {
        brokerActivity = await auditReader.read(profile: nil, server: "memory", limit: 500)
    }

    public func runDoctor() async {
        isLoading = true
        defer { isLoading = false }
        do {
            doctorReport = try await client.doctor()
        } catch {
            report(error)
        }
    }

    @discardableResult
    public func addMemory(content: String, scope: String, kind: String?) async -> Bool {
        clearError()
        do {
            try await client.set(content: content, scope: scope, kind: kind)
            statusMessage = "Memory saved."
            await loadMemories()
            return true
        } catch {
            report(error)
            return false
        }
    }

    @discardableResult
    public func deleteMemory(id: String) async -> Bool {
        clearError()
        do {
            try await client.delete(id: id)
            statusMessage = "Memory deleted."
            if selectedMemoryID == id { selectedMemoryID = nil }
            await loadMemories()
            return true
        } catch {
            report(error)
            return false
        }
    }

    public func copyToPasteboard(_ value: String, label: String) {
        writeToPasteboard(value)
        statusMessage = "\(label) copied to clipboard."
    }

    // clearError() and report(_:) are provided by ModuleViewModelProtocol.
}

// MARK: - Vault

public enum VaultIntakePhase: Sendable, Equatable {
    case idle
    case previewing
    case reviewing
    case staging
    case promoting
    case done
    case failed(String)
}

/// The D1 handshake, as the view model needs it: one call that answers whether
/// the value surface may be shown.
public protocol VaultAccessChecking: Sendable {
    func perform(profile: String?) async -> VaultValueAccess
    func performWithPresence(profile: String?) async -> (decision: VaultValueAccess, presence: Bool)
}

public extension VaultAccessChecking {
    func performWithPresence(profile: String?) async -> (decision: VaultValueAccess, presence: Bool) {
        let decision = await perform(profile: profile)
        return (decision, decision.status?.presenceConfigured == true)
    }
}

extension VaultAccessHandshake: VaultAccessChecking {}

@MainActor
public protocol VaultClientProtocol: Sendable {
    var isInstalled: Bool { get }
    func availability(profile: String?) async -> VaultAvailability
    func version(profile: String?) async throws -> String
    func unlock(passphrase: String, ttl: String, profile: String?) async throws
    func unlockForCredentials(passphrase: String, ttl: String, profile: String?) async throws -> VaultClipboardTarget?
    func lock(profile: String?) async throws
    func list(profile: String?) async throws -> [VaultEntrySummary]
    /// `search --scope paths`: path and field-name matches, no value scan.
    func searchPaths(query: String, profile: String?) async throws -> [VaultEntrySummary]
    /// `access fields`: the ungated metadata projection of one entry.
    func fields(path: String, profile: String?) async throws -> VaultEntryDetail
    func delete(path: String, profile: String?) async throws -> VaultDeleteConfirmation
    func intakePreview(files: [URL], profile: String?) async throws -> VaultIntakeResponse
    func approvalList(profile: String?) async throws -> [VaultApprovalRequest]
    func approvalDecide(id: String, approve: Bool, profile: String?) async throws -> VaultApprovalOutcome
    func intakeStage(files: [URL], ocrTexts: [URL: URL], moveToTrash: Bool, profile: String?) async throws -> VaultIntakeResponse
    func intakeReviewBatches(profile: String?) async throws -> [String]
    func intakePromote(importID: String, overwrite: Bool, profile: String?) async throws
}

public extension VaultClientProtocol {
    func unlockForCredentials(passphrase: String, ttl: String, profile: String?) async throws -> VaultClipboardTarget? {
        try await unlock(passphrase: passphrase, ttl: ttl, profile: profile)
        return nil
    }

    func approvalList(profile: String?) async throws -> [VaultApprovalRequest] {
        throw CLIRunnerError.invalidJSON(description: "approval service unavailable")
    }

    func approvalDecide(id: String, approve: Bool, profile: String?) async throws -> VaultApprovalOutcome {
        throw CLIRunnerError.invalidJSON(description: "approval service unavailable")
    }
}

extension VaultClient: VaultClientProtocol {}

public final class VaultViewModel: ObservableObject, ModuleViewModelProtocol {
    @Published public var availability: VaultAvailability = .checking {
        didSet {
            if availability != .ready {
                hideValues(reason: "vault_not_ready")
                invalidatePendingDetail()
            }
        }
    }
    @Published public var versionLine: String?
    /// The D1 decision. Conservative until the first handshake answers:
    /// value controls stay hidden while this is `.checking` or `.disabled`.
    @Published public private(set) var valueAccess: VaultValueAccess = .checking
    /// D3: one released value at a time, visible for a bounded window only.
    @Published public private(set) var visibleValue: VaultValueVisibility?
    @Published public private(set) var remainingSeconds: Int?
    @Published public private(set) var isAwaitingValue = false
    @Published public private(set) var copyReceipt: VaultCopyReceipt?
    @Published public private(set) var presenceConfigured = false
    @Published public private(set) var rateLimited = false
    @Published public internal(set) var isWriting = false
    @Published public internal(set) var clearIntent: VaultClearIntent?
    @Published public var entries: [VaultEntrySummary] = []
    @Published public var selectedPath: String?
    @Published public var detail: VaultEntryDetail?
    @Published public var brokerActivity: [AuditEntry] = []

    @Published public var searchText = ""
    @Published public var passphrase = ""
    @Published public var sessionTTL = "15m"
    @Published public var isDeleting = false
    @Published public var deleteConfirmation: VaultDeleteConfirmation?
    @Published public var approvalRequests: [VaultApprovalRequest] = []
    @Published public private(set) var approvalSnapshot: VaultApprovalSnapshot?
    @Published public var approvalOutcome: VaultApprovalOutcome?
    @Published public var isLoadingApprovals = false
    @Published public private(set) var isDecidingApproval = false

    @Published public var intakeFiles: [URL] = []
    @Published public var intakePreview: VaultIntakeResponse?
    @Published public var intakeDrafts: [VaultIntakeReviewDraft] = []
    @Published public var intakeImportID: String?
    @Published public var intakePhase: VaultIntakePhase = .idle
    @Published public var intakeReviewComplete = false
    @Published public private(set) var intakeReviewSnapshot: VaultIntakeReviewSnapshot?
    @Published public var intakeMoveToTrash = false

    @Published public var isLoading = false
    @Published public var isUnlocking = false
    @Published public var errorMessage: String?
    @Published public var errorDetail: String?
    @Published public var isBinaryNotFound = false
    @Published public var statusMessage: String?

    private let client: any VaultClientProtocol
    private let handshake: any VaultAccessChecking
    private let valueClient: any VaultValueOperating
    let writeClient: any VaultAccessWriting
    private let copyClient: any VaultClipboardOperating
    private let presenceClient: any VaultPresenceUnlocking
    private let requestBudget: VaultRequestBudget
    private let copyRecovery: VaultCopyRecovery
    let valueLogger: any VaultValueLogging
    private let valueClock: () -> ContinuousClock.Instant
    private let visibilityWindow: Double
    private let valueTickInterval: Double
    private let auditReader = AuditLogReader()
    private let clipboardWriter: @MainActor (String, Bool) -> Void
    private var generation = 0
    /// Invalidates in-flight value requests and display windows.
    private var valueGeneration = 0
    private var valueTask: Task<Void, Never>?
    private var valueClockTask: Task<Void, Never>?
    private var budgetTask: Task<Void, Never>?
    private var unlockTask: Task<Void, Never>?
    private var unlockedTarget: VaultClipboardTarget?
    private var mayDisplayValues = true
    /// D1's access generation. Every refresh, lock or update invalidates the
    /// ones before it, so an older handshake result can never republish an
    /// enabled value surface (review B4).
    private var accessGeneration = 0
    private var approvalGeneration = 0
    private var intakeGeneration = 0

    public init(
        client: any VaultClientProtocol = VaultClient(),
        handshake: any VaultAccessChecking = VaultAccessHandshake(),
        clipboardWriter: (@MainActor (String, Bool) -> Void)? = nil,
        valueClient: any VaultValueOperating = VaultValueClient(),
        writeClient: any VaultAccessWriting = VaultValueClient(),
        copyClient: any VaultClipboardOperating = VaultValueClient(),
        presenceClient: any VaultPresenceUnlocking = VaultValueClient(),
        requestBudget: VaultRequestBudget? = nil,
        copyRecovery: VaultCopyRecovery? = nil,
        valueLogger: any VaultValueLogging = OSLogVaultValueLogger(),
        valueClock: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        visibilityWindow: Double = 30,
        valueTickInterval: Double = 1
    ) {
        self.client = client
        self.handshake = handshake
        self.clipboardWriter = clipboardWriter ?? { value, concealed in
            writeToPasteboard(value, concealed: concealed)
        }
        self.valueClient = valueClient
        self.writeClient = writeClient
        self.copyClient = copyClient
        self.presenceClient = presenceClient
        self.requestBudget = requestBudget ?? VaultRequestBudget(now: valueClock)
        self.copyRecovery = copyRecovery ?? VaultCopyRecovery()
        self.valueLogger = valueLogger
        self.valueClock = valueClock
        self.visibilityWindow = visibilityWindow
        self.valueTickInterval = max(0.05, valueTickInterval)
    }

    public var isInstalled: Bool { client.isInstalled }

    public var isReady: Bool { availability == .ready }

    /// Whether a value control may be shown at all (design §7.4 D1).
    public var valueControlsAvailable: Bool { valueAccess.isEnabled }

    /// D3: a control is enabled only for an `enabled` handshake whose gate is
    /// `required`, whose approval method is an OS dialog and whose matching
    /// capability is advertised. Copy stays out of the UI until
    /// `capabilities.copy` is true.
    public func valueControlReason(_ operation: VaultValueOperation) -> String? {
        valuePolicyReason(operation) ?? valueBusyReason
    }

    private var valueBusyReason: String? {
        if isAwaitingValue { return "An approval is already pending." }
        if isWriting { return "A credential change is in progress." }
        return requestBudget.isFull ? VaultRequestBudget.limitReason : nil
    }

    private func valuePolicyReason(_ operation: VaultValueOperation) -> String? {
        switch valueAccess {
        case .checking:
            return "Checking Symaira Vault capabilities…"
        case .disabled(let blocker):
            return blocker.reason
        case .enabled(let status):
            guard status.valueGate == "required" else {
                return "Value approval is \(status.valueGate) in the vault configuration."
            }
            guard status.approvalAvailable,
                  VaultAccessStatus.valueApprovalMethods.contains(status.approvalMethod) else {
                return "This Mac cannot present an approval (\(status.approvalMethod))."
            }
            guard status.capabilities.contains(operation.capability) else {
                return "Symaira Vault does not offer \(operation.rawValue)."
            }
            return nil
        }
    }

    public func canUseValue(_ operation: VaultValueOperation) -> Bool {
        valueControlReason(operation) == nil
    }

    public var canCopyValue: Bool {
        guard case .enabled(let status) = valueAccess else { return false }
        return status.capabilities.contains(.copy)
    }

    public var homebrewCommand: String { "brew install \(VaultClient.homebrewFormula)" }

    /// Entries grouped by their first path component, for the sidebar list.
    public var groupedEntries: [(group: String, entries: [VaultEntrySummary])] {
        Dictionary(grouping: entries, by: \.group)
            .map { (group: $0.key, entries: $0.value.sorted { $0.path < $1.path }) }
            .sorted { $0.group < $1.group }
    }

    public func refresh() async {
        hideValues(reason: "refresh")
        invalidatePendingDetail()
        invalidateApprovalReview()
        isLoading = true
        clearError()
        defer { isLoading = false }

        // D1: the capability check runs on entering Credentials and after any
        // update, before anything offers a value control. The surface is
        // disabled while the answer is unknown and an answer that belongs to an
        // older request is dropped.
        valueAccess = .checking
        accessGeneration &+= 1
        let accessRequest = accessGeneration
        presenceConfigured = false
        let checked = await handshake.performWithPresence(profile: nil)
        if accessRequest == accessGeneration {
            valueAccess = checked.decision
            presenceConfigured = checked.presence
        }

        availability = await client.availability(profile: nil)
        await loadActivity()

        switch availability {
        case .ready:
            versionLine = try? await client.version(profile: nil)
            guard availability == .ready else { return }
            await loadEntries()
        case .missing, .locked, .checking, .failed:
            entries = []
            detail = nil
            selectedPath = nil
        }
    }

    /// Re-runs the D1 capability check after an update (design §7.4 D1: "on
    /// entering Credentials and after any update").
    ///
    /// The previous decision is withdrawn before the await, so a value control
    /// can never stay usable while the new status is unknown; the result is
    /// published only when it still belongs to the newest request.
    public func refreshValueAccess() async {
        hideValues(reason: "access_refresh")
        valueAccess = .checking
        accessGeneration &+= 1
        let accessRequest = accessGeneration
        presenceConfigured = false
        let checked = await handshake.performWithPresence(profile: nil)
        guard accessRequest == accessGeneration else { return }
        valueAccess = checked.decision
        presenceConfigured = checked.presence
    }

    /// Withdraws the value surface and ignores every handshake still in flight.
    private func invalidateValueAccess() {
        hideValues(reason: "access_invalidated")
        accessGeneration &+= 1
        valueAccess = .checking
    }

    public func setIntakeFiles(_ files: [URL]) {
        invalidateIntake()
        intakeFiles = files
        intakePhase = .idle
    }

    public func previewIntake() async {
        guard !intakeFiles.isEmpty else { return }
        let requestGeneration = intakeGeneration
        let files = intakeFiles
        intakePhase = .previewing; clearError()
        do {
            let response = try await client.intakePreview(files: files, profile: nil)
            guard requestGeneration == intakeGeneration, files == intakeFiles else { return }
            intakePreview = response
            intakeDrafts = response.results.filter(\.isOK).map(VaultIntakeReviewDraft.init)
            intakeImportID = nil
            intakeReviewSnapshot = nil
            intakeReviewComplete = false
            intakePhase = .reviewing
        } catch { if requestGeneration == intakeGeneration { intakePhase = .failed(error.localizedDescription); report(error) } }
    }

    public func stageIntake() async {
        guard !intakeFiles.isEmpty else { return }
        let requestGeneration = intakeGeneration
        let files = intakeFiles
        intakePhase = .staging; clearError()
        do {
            let response = try await client.intakeStage(files: files, ocrTexts: [:], moveToTrash: intakeMoveToTrash, profile: nil)
            guard requestGeneration == intakeGeneration, files == intakeFiles else { return }
            guard let importID = response.importID, !importID.isEmpty else {
                intakePhase = .failed("Vault service did not return an import ID.")
                errorMessage = "Vault service did not return an import ID; promotion is unavailable."
                return
            }
            intakeImportID = importID
            intakePreview = response
            intakeDrafts = response.results.filter(\.isOK).map(VaultIntakeReviewDraft.init)
            intakeReviewSnapshot = nil
            intakeReviewComplete = false
            intakePhase = .reviewing
        } catch { if requestGeneration == intakeGeneration { intakePhase = .failed(error.localizedDescription); report(error) } }
    }

    /// Binds review approval to the exact staged batch, source bytes and
    /// sanitized target snapshot. A Boolean alone is not an authorization.
    public func markIntakeReviewed() {
        guard let importID = intakeImportID, !importID.isEmpty, !intakeDrafts.isEmpty else {
            errorMessage = "Stage an intake batch before reviewing it."
            return
        }
        intakeReviewSnapshot = VaultIntakeReviewSnapshot(
            importID: importID,
            sourceFiles: intakeFiles.map(sourceSnapshot),
            drafts: intakeDrafts
        )
        intakeReviewComplete = true
    }

    public func promoteIntake(overwrite: Bool = false) async {
        guard let snapshot = intakeReviewSnapshot, intakeReviewComplete,
              snapshot.importID == intakeImportID else {
            errorMessage = "Review the staged intake before promoting it."
            return
        }
        guard snapshot.sourceFiles == intakeFiles.map(sourceSnapshot), snapshot.drafts == intakeDrafts else {
            intakeReviewComplete = false
            intakeReviewSnapshot = nil
            errorMessage = "The staged intake changed; review it again before promoting."
            return
        }
        let requestGeneration = intakeGeneration
        intakePhase = .promoting; clearError()
        do {
            try await client.intakePromote(importID: snapshot.importID, overwrite: overwrite, profile: nil)
            guard requestGeneration == intakeGeneration, snapshot == intakeReviewSnapshot else { return }
            intakePhase = .done
            statusMessage = "Intake batch promoted and confirmed by the vault service."
        } catch { if requestGeneration == intakeGeneration { intakePhase = .failed(error.localizedDescription); report(error) } }
    }

    public func clearIntake() {
        invalidateIntake()
    }

    private func invalidateIntake() {
        intakeGeneration &+= 1
        intakeFiles = []
        intakePreview = nil
        intakeDrafts = []
        intakeImportID = nil
        intakeReviewSnapshot = nil
        intakeReviewComplete = false
        intakePhase = .idle
    }

    private func sourceSnapshot(_ url: URL) -> VaultIntakeSourceSnapshot {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let data = (try? Data(contentsOf: url)) ?? Data()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return VaultIntakeSourceSnapshot(
            path: url.path,
            size: Int64(values?.fileSize ?? data.count),
            modified: values?.contentModificationDate,
            sha256: digest
        )
    }

    public func deleteEntry(path: String) async {
        isDeleting = true; clearError(); invalidatePendingDetail()
        defer { isDeleting = false }
        do {
            deleteConfirmation = try await client.delete(path: path, profile: nil)
            entries.removeAll { $0.path == path }; selectedPath = nil; detail = nil
            statusMessage = "Secret deleted and absence confirmed by the vault service."
            await refreshValueAccess()
        } catch is CancellationError {
            // Cancelling the task terminates the child; that is not a failure
            // of the vault, so it must not surface as one.
            statusMessage = "Delete cancelled."
            await refreshValueAccess()
        } catch { report(error) }
    }

    public func loadEntries() async {
        clearError()
        do {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            entries = query.isEmpty
                ? try await client.list(profile: nil)
                : try await client.searchPaths(query: query, profile: nil)
            if let selectedPath, !entries.contains(where: { $0.path == selectedPath }) {
                self.selectedPath = nil
                detail = nil
            }
        } catch {
            report(error)
        }
    }

    /// Loads the server-owned approval queue; Brain stores only a sanitized snapshot.
    public func loadApprovals() async {
        approvalGeneration &+= 1
        approvalSnapshot = nil
        approvalOutcome = nil
        let requestGeneration = approvalGeneration
        isLoadingApprovals = true
        defer { if approvalGeneration == requestGeneration { isLoadingApprovals = false } }
        do {
            let requests = try await client.approvalList(profile: nil)
            guard !Task.isCancelled, approvalGeneration == requestGeneration else { return }
            approvalRequests = requests
            approvalSnapshot = nil
            approvalOutcome = nil
        } catch {
            guard approvalGeneration == requestGeneration else { return }
            approvalRequests = []
            approvalSnapshot = nil
            approvalOutcome = nil
            errorMessage = "Unable to load approval requests."
            errorDetail = nil
        }
    }

    public func reviewApproval(_ request: VaultApprovalRequest) {
        guard approvalRequests.contains(request), request.isPending, !request.isExpired else {
            errorMessage = "That approval request is stale or expired."
            approvalSnapshot = nil
            return
        }
        if approvalSnapshot?.request.id != request.id {
            approvalGeneration &+= 1
        }
        approvalOutcome = nil
        approvalSnapshot = VaultApprovalSnapshot(request: request, generation: approvalGeneration)
    }

    public func decideReviewedApproval(approve: Bool) async {
        guard !isDecidingApproval else { return }
        guard let snapshot = approvalSnapshot else { errorMessage = "Review an approval request before deciding."; return }
        guard snapshot.generation == approvalGeneration,
              approvalRequests.contains(snapshot.request), snapshot.request.isPending, !snapshot.request.isExpired else {
            errorMessage = "That approval request is stale or expired."
            approvalSnapshot = nil
            return
        }
        // Re-read immediately before the mutating call; the UI list is only a
        // rendering cache and may have become stale while the human reviewed it.
        isDecidingApproval = true
        defer { isDecidingApproval = false }
        do {
            let fresh = try await client.approvalList(profile: nil)
            guard !Task.isCancelled, snapshot.generation == approvalGeneration,
                  fresh.contains(snapshot.request), !snapshot.request.isExpired else {
                if snapshot.generation == approvalGeneration { approvalSnapshot = nil; errorMessage = "That approval request is stale or expired." }
                return
            }
            let outcome = try await client.approvalDecide(id: snapshot.request.id, approve: approve, profile: nil)
            // Cancellation here cannot undo a request already sent to Vault;
            // it only prevents an unbound/late result from being shown.
            guard !Task.isCancelled, snapshot.generation == approvalGeneration,
                  outcome.id == snapshot.request.id,
                  outcome.status == (approve ? "approved" : "denied") else { return }
            approvalOutcome = outcome
            approvalSnapshot = nil
            approvalRequests.removeAll { $0.id == outcome.id }
            statusMessage = approve ? "Agent approval recorded. No credential value was released."
                                    : "Agent denial recorded. No credential value was released."
        } catch is CancellationError {
            return
        } catch {
            guard snapshot.generation == approvalGeneration else { return }
            errorMessage = "Approval decision could not be confirmed."
            errorDetail = nil
        }
    }

    public func cancelApprovalReview() {
        invalidateApprovalReview()
    }

    private func invalidateApprovalReview(clearRequests: Bool = false) {
        approvalGeneration &+= 1
        approvalSnapshot = nil
        approvalOutcome = nil
        isLoadingApprovals = false
        if clearRequests { approvalRequests = [] }
    }

    /// Reads the symbrain broker audit log and keeps the vault server's calls.
    public func loadActivity() async {
        brokerActivity = await auditReader.read(profile: nil, server: "vault", limit: 500)
    }

    public var unlockReason: String? {
        if isUnlocking || unlockTask != nil { return "An unlock is already in progress." }
        if isLoading { return "Checking whether this vault supports system approval." }
        if !presenceConfigured, passphrase.isEmpty { return "Enter the vault passphrase to unlock." }
        return nil
    }

    public func startUnlock() {
        guard unlockReason == nil else { return }
        unlockTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.unlockTask = nil }
            await self.unlock()
        }
    }

    public func cancelUnlock() { unlockTask?.cancel(); passphrase = "" }

    public func unlock(profile: String? = nil) async {
        guard !isUnlocking, !isLoading, !Task.isCancelled else { return }
        let usePresence = presenceConfigured
        let input = usePresence ? "" : passphrase
        passphrase = ""
        guard usePresence || !input.isEmpty else {
            errorMessage = "Enter your vault passphrase to unlock."
            return
        }
        let ttl = sessionTTL
        isUnlocking = true
        clearError()
        defer { isUnlocking = false; passphrase = "" }
        do {
            let target: VaultClipboardTarget?
            if usePresence {
                target = try await presenceClient.unlockPresence(ttl: ttl, profile: profile)
            } else {
                target = try await client.unlockForCredentials(passphrase: input, ttl: ttl, profile: profile)
            }
            unlockedTarget = target
            try Task.checkCancellation()
            statusMessage = "Vault unlocked."
            await refresh()
        } catch is CancellationError {
            errorMessage = "Vault unlock cancelled."
        } catch {
            // No implicit second prompt and no CLI output in the UI.
            errorMessage = "Symaira Vault could not unlock. Try again when you are ready."
            errorDetail = nil
        }
    }

    public func lock() async {
        hideValues(reason: "locked")
        generation &+= 1
        invalidateValueAccess()
        invalidateIntake()
        invalidatePendingDetail()
        invalidateApprovalReview()
        clearError()
        do {
            try await client.lock(profile: nil)
            approvalRequests = []
            entries = []
            detail = nil
            selectedPath = nil
            statusMessage = "Vault locked."
            await refresh()
        } catch {
            report(error)
        }
    }

    /// Selects an entry and loads its metadata projection (`access fields`).
    ///
    /// The projection is ungated structural metadata (design §5.10, §7.4 D2):
    /// names, kinds, revealability, count and the version token. It is the only
    /// entry read this view model performs, and it never carries a value.
    public func select(path: String) async {
        hideValues(reason: "selection")
        invalidatePendingDetail()
        invalidateApprovalReview()
        selectedPath = path
        detail = nil
        clearError()
        await loadDetail(path: path)
    }

    /// Re-reads the selected entry's metadata (after a write, or on demand).
    public func loadDetail(path: String) async {
        guard availability == .ready else { return }
        let requestGeneration = generation
        do {
            let loaded = try await client.fields(path: path, profile: nil)
            guard !Task.isCancelled, generation == requestGeneration,
                  selectedPath == path, availability == .ready else { return }
            detail = loaded
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration, selectedPath == path else { return }
            detail = nil
            report(error)
        }
    }

    private func invalidatePendingDetail() {
        generation &+= 1
        detail = nil
    }

    private func copyToPasteboard(
        _ value: String,
        label: String,
        intent: VaultCopyIntent = .ordinary
    ) {
        clipboardWriter(value, intent == .revealedSensitive)
        statusMessage = "\(label) copied to clipboard."
    }

    public func copyInstallCommand() {
        copyToPasteboard(homebrewCommand, label: "Install command")
    }

    // MARK: - Approved value requests

    public func requestReveal(path: String, field: String, forEditing: Bool = false) {
        guard let detail, detail.path == path,
              detail.fields.contains(where: { $0.name == field && $0.revealable && $0.kind == "string" }) else { return }
        _ = startValueRequest(.reveal, path: path, field: field, version: detail.version, forEditing: forEditing)
    }

    public func requestTotp(path: String) {
        guard let detail, detail.path == path else { return }
        _ = startValueRequest(.totp, path: path, field: VaultValueClient.totpField, version: detail.version)
    }

    public func requestCopy(path: String, field: String) {
        guard let detail, detail.path == path,
              detail.fields.contains(where: { $0.name == field && $0.revealable && $0.kind == "string" }) else { return }
        _ = startValueRequest(.copy, path: path, field: field, version: detail.version)
    }

    public func revealedForEditing(_ field: String) -> String? {
        guard let value = visibleValue, value.forEditing, value.field == field, valueClock() < value.expiresAt else { return nil }
        return value.text
    }

    public var visibleReadValue: VaultValueVisibility? {
        guard let value = visibleValue, !value.forEditing, valueClock() < value.expiresAt else { return nil }
        return value
    }

    /// The OS approval sheet may take focus. Hide pixels immediately without
    /// cancelling a pending approval just because the sheet is now key.
    public func setValuePresentationActive(_ active: Bool) {
        mayDisplayValues = active
        if !active { clearVisibleValue(reason: "window_inactive") }
    }

    public func requestValue(
        _ operation: VaultValueOperation, path: String, field: String, version: String
    ) async {
        guard !Task.isCancelled,
              let task = startValueRequest(operation, path: path, field: field, version: version) else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    @discardableResult
    private func startValueRequest(
        _ operation: VaultValueOperation, path: String, field: String, version: String, forEditing: Bool = false
    ) -> Task<Void, Never>? {
        guard availability == .ready, valuePolicyReason(operation) == nil, !isAwaitingValue, !isWriting else { return nil }
        guard requestBudget.admit() else { updateBudgetFeedback(); return nil }
        updateBudgetFeedback()
        clearVisibleValue(reason: "superseded")
        // Linearize ownership before giving an old task a chance to finish.
        // Cancel → start can interleave with a suspended old task's defer.
        valueGeneration &+= 1
        let token = valueGeneration
        isAwaitingValue = true
        clearError()
        valueLogger.record(.requested(operation.rawValue))
        let task = Task { @MainActor [weak self] in
            await self?.performValueRequest(operation, path: path, field: field, version: version,
                                            forEditing: forEditing, token: token)
            return ()
        }
        valueTask = task
        return task
    }

    private func performValueRequest(
        _ operation: VaultValueOperation, path: String, field: String, version: String, forEditing: Bool, token: Int
    ) async {
        defer { if token == valueGeneration { valueTask = nil; isAwaitingValue = false } }
        do {
            try Task.checkCancellation()
            if operation == .copy {
                let target: VaultClipboardTarget
                do {
                    target = try await copyClient.resolveClipboardTarget(profile: unlockedTarget?.profile)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw VaultValueError.cli(code: "copy_target_unavailable", exitCode: 1)
                }
                try Task.checkCancellation()
                if let unlockedTarget, !target.sameSession(as: unlockedTarget) {
                    throw VaultValueError.cli(code: "copy_unlock_target_changed", exitCode: 1)
                }
                let attempt = try copyRecovery.beginCopy(
                    supportsRecoveryToken: valueAccess.status?.supportsClipboardRecoveryToken == true, target: target
                )
                defer { copyRecovery.finishCopy() }
                let receipt = try await copyClient.copy(path: path, field: field, version: version,
                                                        target: target, recoveryToken: attempt.token)
                // A successful copy is already external state, even if its UI
                // became stale. Atomically replace only this attempt's marker.
                await copyRecovery.record(receipt, attemptID: attempt.id, using: copyClient)?.value
                guard token == valueGeneration, !Task.isCancelled else { return }
                copyReceipt = receipt
                valueLogger.record(.released(operation.rawValue))
                return
            }
            let released = operation == .reveal
                ? try await valueClient.reveal(path: path, field: field, version: version, profile: nil)
                : try await valueClient.totp(path: path, version: version, profile: nil)
            guard !Task.isCancelled, token == valueGeneration, availability == .ready, mayDisplayValues,
                  valuePolicyReason(operation) == nil, released.path == path, released.field == field,
                  released.version == version else { return }
            let now = valueClock()
            let deadline = VaultValueVisibility.deadline(now: now, visibilityWindow: visibilityWindow,
                                                           period: released.period, remaining: released.remaining)
            guard now < deadline else { return }
            visibleValue = VaultValueVisibility(kind: operation == .reveal ? .revealed : .totp,
                                                field: field, text: released.text, expiresAt: deadline, forEditing: forEditing)
            remainingSeconds = visibleValue?.remainingSeconds(at: now)
            valueLogger.record(.released(operation.rawValue))
            startValueClock(token: token)
        } catch is CancellationError {
            guard token == valueGeneration else { return }
            statusMessage = "Vault approval request cancelled."
            valueLogger.record(.hidden("cancelled"))
        } catch {
            guard token == valueGeneration, !Task.isCancelled else { return }
            reportAccessFailure(error, fallback: "Symaira Vault could not release the value.")
        }
    }

    func reportAccessFailure(_ error: any Error, fallback: String) {
        let failure = error as? VaultValueError
        let code = failure?.code ?? "unknown_error"
        valueLogger.record(.failed(code))
        errorDetail = nil
        if failure == .bindingRejected {
            valueAccess = .disabled(.binaryBindingFailed)
            hideValues(reason: "identity_rejected")
            errorMessage = VaultValueAccessBlocker.binaryBindingFailed.reason
        } else if code == "entry_changed" {
            errorMessage = "This credential changed. Reopen it to review the latest fields before trying again."
        } else if code == "copy_recovery_unavailable" {
            errorMessage = "Copy did not start because clipboard recovery could not be saved."
        } else if code == "copy_target_unavailable" {
            errorMessage = "Copy did not start because Symaira Vault could not identify the selected vault."
        } else if code == "copy_unlock_target_changed" {
            errorMessage = "The selected vault changed. Unlock it again before copying."
        } else if code == "copy_recovery_queue_full" {
            errorMessage = "Copy did not start because clipboard recovery is full. Relaunch to recover earlier copies."
        } else if code == "copy_in_progress" {
            errorMessage = "Another copy request is still finishing. Wait, then try again."
        } else {
            errorMessage = fallback
            errorDetail = code
        }
    }

    private func updateBudgetFeedback() {
        budgetTask?.cancel()
        rateLimited = requestBudget.isFull
        guard let deadline = requestBudget.nextAdmission else { return }
        let delay = max(.zero, valueClock().duration(to: deadline))
        budgetTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.rateLimited = self?.requestBudget.isFull == true
        }
    }

    public func cancelValueRequest() {
        hideValues(reason: "cancelled")
        statusMessage = "Vault approval request cancelled."
    }

    public func hideValues(reason: String = "manual") {
        valueGeneration &+= 1
        valueTask?.cancel()
        valueTask = nil
        isAwaitingValue = false
        clearVisibleValue(reason: reason)
    }

    public func valueClockDidTick() {
        guard let visible = visibleValue else { return }
        let now = valueClock()
        if now >= visible.expiresAt {
            clearVisibleValue(reason: "expired")
        } else {
            remainingSeconds = visible.remainingSeconds(at: now)
        }
    }

    private func clearVisibleValue(reason: String) {
        visibleValue = nil
        remainingSeconds = nil
        valueClockTask?.cancel()
        valueClockTask = nil
        valueLogger.record(.hidden(reason))
    }

    private func startValueClock(token: Int) {
        valueClockTask?.cancel()
        valueClockTask = Task { @MainActor [weak self] in
            while let self, token == self.valueGeneration, !Task.isCancelled,
                  let expiry = self.visibleValue?.expiresAt {
                let delay = max(.zero, min(.seconds(self.valueTickInterval), self.valueClock().duration(to: expiry)))
                do { try await Task.sleep(for: delay) } catch { return }
                guard token == self.valueGeneration, !Task.isCancelled else { return }
                self.valueClockDidTick()
            }
        }
    }

    // clearError() and report(_:) are provided by ModuleViewModelProtocol.
}

// MARK: - Skills

@MainActor
public final class SkillsViewModel: ObservableObject, ModuleViewModelProtocol {
    @Published public var library: SkillLibrary?
    @Published public var statusReport: SkillStatusReport?
    @Published public var targetsReport: SkillTargetsReport?
    @Published public var logEntries: [SkillLogEntry] = []
    @Published public var doctorReport: SkillsDoctorReport?
    @Published public var brokerActivity: [AuditEntry] = []

    @Published public var searchText = ""
    @Published public var targetFilter = "all"
    @Published public var selectedSkillName: String?
    /// The plan from the last `sync --dry-run`, shown before a live sync.
    @Published public var syncPlan: SkillSyncReport?
    @Published public var syncResult: SkillSyncReport?

    @Published public var isLoading = false
    @Published public var isSyncing = false
    @Published public var errorMessage: String?
    @Published public var errorDetail: String?
    @Published public var isBinaryNotFound = false
    @Published public var availability: RuntimeAvailability = .checking
    @Published public var statusMessage: String?

    private let client: SkillsClient
    private let auditReader = AuditLogReader()

    public init(client: SkillsClient = SkillsClient()) {
        self.client = client
    }

    public var isInstalled: Bool { client.isInstalled }

    /// Skills ships inside symbrain, so the only thing that can be missing
    /// is symbrain itself.
    public var homebrewCommand: String { "brew install danieljustus/tap/symaira" }

    /// Library skills narrowed by the search field (name or description).
    public var skills: [SkillSummary] {
        let all = library?.skills ?? []
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(query)
                || ($0.description ?? "").lowercased().contains(query)
        }
    }

    public var selectedSkill: SkillSummary? {
        library?.skills.first { $0.name == selectedSkillName }
    }

    /// The harnesses the skill core knows about, for the target picker.
    public var targetOptions: [String] {
        ["all"] + (targetsReport?.rows.map(\.target) ?? [])
    }

    public func refresh() async {
        isLoading = true
        clearError()
        defer { isLoading = false }

        guard client.isInstalled else {
            isBinaryNotFound = true
            availability = .missing
            errorMessage = "The \u{201C}symaira agents\u{201D} command could not be found. Install it with "
                + "`brew install danieljustus/tap/symaira`."
            return
        }

        availability = .ready
        await loadLibrary()
        await loadStatus()
        await loadTargets()
        await loadLog()
        await loadActivity()
    }

    public func loadLibrary() async {
        do {
            library = try await client.library()
            if let selectedSkillName,
               !(library?.skills.contains { $0.name == selectedSkillName } ?? false) {
                self.selectedSkillName = nil
            }
        } catch {
            report(error)
        }
    }

    public func loadStatus() async {
        do {
            statusReport = try await client.status(target: targetFilter)
        } catch {
            report(error)
        }
    }

    public func loadTargets() async {
        do {
            targetsReport = try await client.targets()
        } catch {
            // Non-fatal: targets are one tab of several.
            targetsReport = nil
        }
    }

    public func loadLog() async {
        do {
            logEntries = try await client.log().sorted { $0.ts > $1.ts }
        } catch {
            logEntries = []
        }
    }

    /// Reads the symbrain broker audit log and keeps the skills server's calls.
    public func loadActivity() async {
        brokerActivity = await auditReader.read(profile: nil, server: "skills", limit: 500)
    }

    public func runDoctor() async {
        isLoading = true
        clearError()
        defer { isLoading = false }
        do {
            doctorReport = try await client.doctor()
        } catch {
            report(error)
        }
    }

    /// Runs `sync --dry-run` and keeps the plan. Nothing is written.
    public func previewSync() async {
        isSyncing = true
        clearError()
        syncResult = nil
        defer { isSyncing = false }
        do {
            syncPlan = try await client.sync(dryRun: true, target: targetFilter)
            statusMessage = "Preview: \(syncPlan?.rows.count ?? 0) planned actions."
        } catch {
            report(error)
        }
    }

    /// Runs a live `sync`, writing rendered skills into the harness roots.
    /// Callers must confirm with the user first — this rewrites files outside
    /// SymBrain's own data directory.
    public func applySync() async {
        isSyncing = true
        clearError()
        defer { isSyncing = false }
        do {
            syncResult = try await client.sync(dryRun: false, target: targetFilter)
            syncPlan = nil
            statusMessage = "Synced \(syncResult?.rows.count ?? 0) installs."
            await loadStatus()
            await loadLog()
        } catch {
            report(error)
        }
    }

    public func clearSyncPlan() {
        syncPlan = nil
        syncResult = nil
    }

    public func copyToPasteboard(_ value: String, label: String) {
        writeToPasteboard(value)
        statusMessage = "\(label) copied to clipboard."
    }

    // clearError() and report(_:) are provided by ModuleViewModelProtocol.
}

// MARK: - Pasteboard

/// Small seam for testing clipboard expiry without touching the user's
/// pasteboard. `changeCount` is the ownership token: value equality alone is
/// unsafe because another app may replace the value with the same string.
@MainActor
protocol ClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    func clearContents()
    func setString(_ string: String, forType type: NSPasteboard.PasteboardType)
    func setData(_ data: Data, forType type: NSPasteboard.PasteboardType)
}

@MainActor
private final class SystemClipboardPasteboard: ClipboardPasteboard {
    let pasteboard = NSPasteboard.general
    var changeCount: Int { pasteboard.changeCount }
    func clearContents() { pasteboard.clearContents() }
    func setString(_ string: String, forType type: NSPasteboard.PasteboardType) {
        pasteboard.setString(string, forType: type)
    }
    func setData(_ data: Data, forType type: NSPasteboard.PasteboardType) {
        pasteboard.setData(data, forType: type)
    }
}

@MainActor
final class ClipboardLifetimeController {
    private let pasteboard: ClipboardPasteboard
    private let sleep: @Sendable (Duration) async throws -> Void
    private var expiryTask: Task<Void, Never>?

    init(
        pasteboard: ClipboardPasteboard,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.pasteboard = pasteboard
        self.sleep = sleep
    }

    deinit { expiryTask?.cancel() }

    func write(_ value: String, concealed: Bool, lifetime: Duration = .seconds(30)) {
        expiryTask?.cancel()
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
        if concealed {
            pasteboard.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        }
        guard concealed else { return }
        let expectedChangeCount = pasteboard.changeCount
        let pasteboard = self.pasteboard
        let sleep = self.sleep
        // Deliberately capture only the pasteboard, sleeper, and ownership token.
        // The plaintext value is never retained by the sleeping task.
        expiryTask = Task { @MainActor [pasteboard, expectedChangeCount, sleep] in
            do { try await sleep(lifetime) } catch { return }
            guard !Task.isCancelled, pasteboard.changeCount == expectedChangeCount else { return }
            pasteboard.clearContents()
        }
    }
}

@MainActor private let systemClipboardLifetime = ClipboardLifetimeController(
    pasteboard: SystemClipboardPasteboard()
)

/// Writes a value and bounds its clipboard lifetime. The expiry clears only
/// contents still owned by this write.
@MainActor
func writeToPasteboard(_ value: String, concealed: Bool = false) {
    systemClipboardLifetime.write(value, concealed: concealed)
}
#endif
