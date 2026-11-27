#if os(macOS)
import Foundation

extension VaultViewModel {
    public func writeControlReason(_ capability: VaultAccessCapability) -> String? {
        guard isReady else { return "Unlock Symaira Vault first." }
        guard let status = valueAccess.status, status.capabilities.contains(capability) else {
            return valueAccess.blocker?.reason ?? "Checking Symaira Vault capabilities…"
        }
        if isAwaitingValue { return "An approval is already pending." }
        if isWriting || isDeleting { return "A credential change is in progress." }
        return nil
    }

    public func beginClear(path: String, field: String, version: String) {
        guard writeControlReason(.set) == nil,
              let detail, detail.path == path, detail.version == version,
              detail.fields.contains(where: { $0.name == field && $0.kind == "string" }) else { return }
        clearIntent = VaultClearIntent(path: path, field: field, version: version)
    }

    public func dismissClear() { clearIntent = nil }

    public func confirmClear(_ confirmation: VaultClearIntent) async -> Bool {
        guard clearIntent == confirmation else { return false }
        clearIntent = nil
        guard writeControlReason(.set) == nil, !Task.isCancelled,
              let snapshot = detail, snapshot.path == confirmation.path, snapshot.version == confirmation.version else {
            errorMessage = "This credential changed. Reopen it before clearing a field."
            return false
        }
        let fields = snapshot.fields.filter { $0.name != confirmation.field }
        isWriting = true
        clearError()
        hideValues(reason: "writing")
        defer { isWriting = false }
        do {
            let receipt = try await writeClient.clear(path: snapshot.path, field: confirmation.field,
                                                      version: snapshot.version, profile: nil)
            try applyWrite(receipt, expected: snapshot, fields: fields)
            statusMessage = "Field cleared and verified by Symaira Vault."
            return true
        } catch {
            reportWriteFailure(error, committed: 0)
            return false
        }
    }

    public func saveEdits(path: String, version: String, draft: VaultEditDraft) async -> Bool {
        guard writeControlReason(.set) == nil, !Task.isCancelled, !draft.changedFields.isEmpty else { return false }
        guard var snapshot = detail, snapshot.path == path, snapshot.version == version else {
            errorMessage = "This credential changed. Reopen it before saving your changes."
            return false
        }
        let stringFields = Set(snapshot.fields.filter { $0.kind == "string" }.map(\.name))
        guard draft.changedFields.allSatisfy(stringFields.contains) else { return false }
        isWriting = true
        clearError()
        hideValues(reason: "writing")
        defer { isWriting = false }
        var saved = 0
        do {
            for field in draft.changedFields {
                try Task.checkCancellation()
                guard let value = draft[field], detail == snapshot, isReady else { throw VaultValueError.staleVersion }
                let receipt = try await writeClient.set(path: path, field: field, version: snapshot.version,
                                                        value: value, profile: nil)
                saved += 1
                try applyWrite(receipt, expected: snapshot, fields: snapshot.fields)
                snapshot = VaultEntryDetail(path: path, version: receipt.version,
                                            fieldCount: receipt.fieldCount, fields: snapshot.fields)
            }
            statusMessage = "Changes saved and verified by Symaira Vault."
            return true
        } catch {
            reportWriteFailure(error, committed: saved)
            return false
        }
    }

    public func createEntry(path: String, values: [String: String]) async -> Bool {
        guard writeControlReason(.create) == nil, !Task.isCancelled, !values.isEmpty else { return false }
        isWriting = true
        clearError()
        hideValues(reason: "writing")
        defer { isWriting = false }
        do {
            let receipt = try await writeClient.create(path: path, values: values, profile: nil)
            try Task.checkCancellation()
            guard isReady, receipt.path == path, receipt.field == nil, receipt.fieldCount == values.count else {
                throw VaultValueError.invalidResponse
            }
            let fields = values.keys.sorted().map { VaultFieldDescriptor(name: $0, kind: "string", revealable: true) }
            applySummary(receipt, creating: true)
            detail = VaultEntryDetail(path: path, version: receipt.version, fieldCount: receipt.fieldCount, fields: fields)
            selectedPath = path
            statusMessage = "Credential created and verified by Symaira Vault."
            return true
        } catch {
            reportWriteFailure(error, committed: 0)
            return false
        }
    }

    private func applyWrite(_ receipt: VaultWriteReceipt, expected: VaultEntryDetail, fields: [VaultFieldDescriptor]) throws {
        guard receipt.path == expected.path, receipt.fieldCount == fields.count else { throw VaultValueError.invalidResponse }
        try Task.checkCancellation()
        guard isReady, detail == expected else { throw VaultValueError.staleVersion }
        detail = VaultEntryDetail(path: expected.path, version: receipt.version, fieldCount: receipt.fieldCount, fields: fields)
        applySummary(receipt, creating: false)
    }

    private func applySummary(_ receipt: VaultWriteReceipt, creating: Bool) {
        if let index = entries.firstIndex(where: { $0.path == receipt.path }) {
            let prior = entries[index]
            entries[index] = VaultEntrySummary(path: prior.path, type: prior.type, fieldCount: receipt.fieldCount,
                                               usageHint: prior.usageHint, autoRotate: prior.autoRotate)
        } else if creating {
            searchText = ""
            entries.append(VaultEntrySummary(path: receipt.path, type: "custom", fieldCount: receipt.fieldCount))
        }
    }

    private func reportWriteFailure(_ error: any Error, committed: Int) {
        if error is CancellationError {
            errorMessage = "Stopped waiting for Symaira Vault. Reopen the credential to check which changes were saved."
        } else {
            reportAccessFailure(error, fallback: "Symaira Vault could not verify this change. Reopen the credential before trying again.")
        }
        if committed > 0, let message = errorMessage {
            errorMessage = "\(committed) change(s) verified before stopping. \(message)"
        }
    }
}
#endif