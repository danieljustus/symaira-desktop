import Foundation
import Testing
@testable import SymBrainCore

// The module models are decoded with a plain JSONDecoder on purpose: the CLIs
// return free-form dictionaries whose keys must survive verbatim.

struct MemoryRecordTests {
    @Test func decodesListEntry() throws {
        let json = """
        {
          "id": "734da5e3-a9fa-4d15-9668-3fb3b6833050",
          "content": "Daniel prefers concise commit messages.",
          "scope": "user",
          "metadata": {"source_tool": "hook:claude-code", "confidence": "high"},
          "created_at": "2026-08-10T11:12:48.472717Z",
          "updated_at": "2026-08-10T11:12:48.472717Z",
          "created_by": "hook:claude-code",
          "consolidation_status": "raw",
          "review_status": "approved",
          "importance": 0,
          "decay_factor": 1,
          "tier": "working",
          "expires_at": "2026-08-11T11:12:48.443924Z",
          "access_count": 3
        }
        """
        let record = try JSONDecoder().decode(MemoryRecord.self, from: Data(json.utf8))

        #expect(record.id == "734da5e3-a9fa-4d15-9668-3fb3b6833050")
        #expect(record.scope == "user")
        #expect(record.createdBy == "hook:claude-code")
        #expect(record.reviewStatus == "approved")
        #expect(record.accessCount == 3)
        #expect(record.displayTier == "working")
    }

    @Test func keepsSnakeCaseMetadataKeys() throws {
        let json = """
        {
          "id": "a", "content": "c", "scope": "global",
          "metadata": {"source_tool": "cli", "api_key_hint": "none"},
          "created_at": "2026-08-10T11:12:48Z"
        }
        """
        let record = try JSONDecoder().decode(MemoryRecord.self, from: Data(json.utf8))

        #expect(record.metadata?["source_tool"]?.displayString == "cli")
        #expect(record.metadataPairs.map(\.key) == ["api_key_hint", "source_tool"])
    }

    @Test func reportsEmptyTierAsUntiered() throws {
        let json = """
        {"id": "a", "content": "c", "scope": "agent", "tier": "", "created_at": "2026-08-10T11:12:48Z"}
        """
        let record = try JSONDecoder().decode(MemoryRecord.self, from: Data(json.utf8))

        #expect(record.displayTier == "untiered")
    }

    @Test func decodesSearchHit() throws {
        let json = """
        [{
          "memory": {"id": "a", "content": "c", "scope": "agent", "created_at": "2026-08-10T11:12:48Z"},
          "similarity_score": 1.63848
        }]
        """
        let hits = try JSONDecoder().decode([MemorySearchHit].self, from: Data(json.utf8))

        #expect(hits.count == 1)
        #expect(hits[0].id == "a")
        #expect(hits[0].similarityScore == 1.63848)
    }
}

struct MemoryQueryLogTests {
    @Test func decodesQueryLog() throws {
        let json = """
        {
          "total_queries": 3,
          "tool_breakdown": {"memory_search": 2, "memory_set": 1},
          "actor_breakdown": {"mcp/0.1.0": 3},
          "recent_entries": [{
            "id": "ab4e1763-1753-4524-ae0f-ed56033807b9",
            "actor": "mcp/0.1.0",
            "tool": "memory_search",
            "query_text": "hermes configuration",
            "params": "{}",
            "duration_ms": 244,
            "created_at": "2026-08-08T15:34:40.63654Z"
          }]
        }
        """
        let log = try JSONDecoder().decode(MemoryQueryLog.self, from: Data(json.utf8))

        #expect(log.totalQueries == 3)
        #expect(log.entries.count == 1)
        #expect(log.entries[0].durationMs == 244)
        // Sorted by count descending, then name.
        #expect(log.toolCounts.map(\.name) == ["memory_search", "memory_set"])
        #expect(log.actorCounts.first?.count == 3)
    }

    @Test func toleratesMissingSections() throws {
        let log = try JSONDecoder().decode(
            MemoryQueryLog.self,
            from: Data(#"{"total_queries": 0}"#.utf8)
        )

        #expect(log.entries.isEmpty)
        #expect(log.toolCounts.isEmpty)
    }
}

struct VaultEntryTests {
    @Test func decodesListEntries() throws {
        let json = """
        [{"path": "work/github", "type": "password", "usage_hint": "CI token", "has_value": true, "field_count": 3}]
        """
        let entries = try JSONDecoder().decode([VaultEntrySummary].self, from: Data(json.utf8))

        #expect(entries[0].title == "github")
        #expect(entries[0].group == "work")
        #expect(entries[0].usageHint == "CI token")
        #expect(entries[0].fieldCount == 3)
    }

    @Test func groupsTopLevelEntriesUnderGeneral() throws {
        let entries = try JSONDecoder().decode(
            [VaultEntrySummary].self,
            from: Data(#"[{"path": "router"}]"#.utf8)
        )

        #expect(entries[0].group == "General")
        #expect(entries[0].title == "router")
    }

    /// `search --scope paths` answers paths only; a row must decode without
    /// inventing type, count or a value flag.
    @Test func aSearchHitNeedsOnlyThePath() throws {
        let json = #"[{"path": "work/github", "fields": ["username"]}]"#
        let entries = try JSONDecoder().decode([VaultEntrySummary].self, from: Data(json.utf8))

        #expect(entries[0].path == "work/github")
        #expect(entries[0].type == nil)
        #expect(entries[0].fieldCount == nil)
    }

    /// D2: the detail is the `access fields` projection — names, kinds,
    /// revealability, count, version token; nothing else.
    @Test func decodesTheAccessFieldsProjection() throws {
        let json = """
        {
          "schema_version": 1,
          "path": "work/github",
          "version": "9f2c1da4",
          "field_count": 3,
          "fields": [
            {"name": "password", "kind": "string", "revealable": true},
            {"name": "totp", "kind": "totp", "revealable": true},
            {"name": "attachments", "kind": "attachment", "revealable": false}
          ]
        }
        """
        let detail = try JSONDecoder().decode(VaultEntryDetail.self, from: Data(json.utf8))

        #expect(detail.path == "work/github")
        #expect(detail.version == "9f2c1da4")
        #expect(detail.fieldCount == 3)
        #expect(detail.fields.map(\.name) == ["password", "totp", "attachments"])
        #expect(detail.fields.map(\.kind) == ["string", "totp", "attachment"])
        #expect(detail.fields.map(\.revealable) == [true, true, false])
        #expect(detail.revealableFields.map(\.name) == ["password", "totp"])
        // Every row is masked here (two sensitive names/kinds and one
        // non-revealable kind), so the order is the alphabetical one.
        #expect(detail.sortedFields.map(\.name) == ["attachments", "password", "totp"])
    }

    @Test func classifiesSensitiveFields() {
        #expect(VaultFieldSecurity.isSensitive("password"))
        #expect(VaultFieldSecurity.isSensitive("API_KEY"))
        #expect(VaultFieldSecurity.isSensitive("totp_secret"))
        #expect(VaultFieldSecurity.isSensitive("recovery_key"))
        #expect(VaultFieldSecurity.isSensitive("client_key"))
        #expect(VaultFieldSecurity.isSensitive("PASSWD_backup"))
        #expect(VaultFieldSecurity.isSensitive("pwd_hint"))
        #expect(VaultFieldSecurity.isSensitive("username") == false)
        #expect(VaultFieldSecurity.isSensitive("url") == false)
        #expect(VaultFieldSecurity.isSensitive("notes") == false)
    }

    /// A row is masked by kind as well as by name, so an object or TOTP field is
    /// never treated as displayable metadata.
    @Test func aDescriptorIsMaskedByKindAndByName() {
        #expect(VaultFieldDescriptor(name: "password", kind: "string", revealable: true).isSensitive)
        #expect(VaultFieldDescriptor(name: "code", kind: "totp", revealable: true).isSensitive)
        #expect(VaultFieldDescriptor(name: "notes", kind: "object", revealable: false).isSensitive)
        #expect(VaultFieldDescriptor(name: "username", kind: "string", revealable: true).isSensitive == false)
    }
}

struct MemoryScopeFilterTests {
    @Test func omitsFlagForAllScopes() {
        #expect(MemoryScopeFilter.all.cliValue == nil)
        #expect(MemoryScopeFilter.all.label == "All Scopes")
        #expect(MemoryScopeFilter.project.cliValue == "project")
        #expect(MemoryScopeFilter.project.label == "Project")
    }
}

struct ModuleTimestampTests {
    @Test func parsesFractionalAndPlainTimestamps() {
        #expect(parseModuleTimestamp("2026-08-10T11:12:48.472717Z") != nil)
        #expect(parseModuleTimestamp("2026-06-02T18:34:44+02:00") != nil)
        #expect(parseModuleTimestamp("not a date") == nil)
    }

    @Test func returnsRawStringForUnparsableInput() {
        #expect(formatModuleTimestamp("not a date") == "not a date")
    }
}

struct ReportTextTests {
    @Test func prefersStdoutOverUsageNoiseOnStderr() {
        let report = reportText(
            stdout: "✅ Database: 36 migrations applied",
            stderr: "Error: some health checks failed\nUsage:\n  symmemory doctor [flags]"
        )

        #expect(report == "✅ Database: 36 migrations applied")
    }

    @Test func fallsBackToStderrAndThenPlaceholder() {
        #expect(reportText(stdout: "  ", stderr: "boom") == "boom")
        #expect(reportText(stdout: "", stderr: "") == "No output.")
    }
}

struct AuditEntryIdentityTests {
    @Test func idIsStableAcrossAccesses() throws {
        let json = """
        {"timestamp":"2026-08-10T11:12:48.472717Z","profile":"personal","server":"memory",
         "tool":"memory_search","durationMs":12,"status":"ok"}
        """
        let entry = try JSONDecoder().decode(AuditEntry.self, from: Data(json.utf8))

        #expect(entry.id == entry.id)
        #expect(entry.id.contains("memory_search"))
    }
}


#if os(macOS)
import AppKit

@MainActor
private final class FakeClipboardPasteboard: ClipboardPasteboard {
    var changeCount = 0
    var value: String?
    var concealed = false
    var clearCount = 0

    func clearContents() {
        clearCount += 1
        value = nil
        concealed = false
        changeCount += 1
    }

    func setString(_ string: String, forType: NSPasteboard.PasteboardType) {
        value = string
        changeCount += 1
    }

    func setData(_ data: Data, forType: NSPasteboard.PasteboardType) {
        concealed = true
        changeCount += 1
    }
}

private actor ClipboardManualSleeper {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var nextWaiter: CheckedContinuation<Void, Never>?

    func sleep(_ duration: Duration) async throws {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            nextWaiter?.resume()
            nextWaiter = nil
        }
    }

    func waitForNext() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { nextWaiter = $0 }
    }

    func resumeNext() async {
        await waitForNext()
        waiters.removeFirst().resume()
    }
}

@MainActor
struct ClipboardLifetimeTests {
    @Test func clearsOwnedSecretAfterControllableExpiry() async {
        let fake = FakeClipboardPasteboard()
        let clock = ClipboardManualSleeper()
        let controller = ClipboardLifetimeController(
            pasteboard: fake,
            sleep: { duration in try await clock.sleep(duration) }
        )

        controller.write("test-secret", concealed: true)
        await clock.waitForNext()
        #expect(fake.value == "test-secret")
        #expect(fake.concealed)

        await clock.resumeNext()
        let cleared = await waitUntil { fake.value == nil }
        #expect(cleared)
        #expect(fake.value == nil)
        #expect(fake.clearCount == 2)
    }

    @Test func ownershipTokenKeepsReplacementWithSameValue() async {
        let fake = FakeClipboardPasteboard()
        let clock = ClipboardManualSleeper()
        let controller = ClipboardLifetimeController(
            pasteboard: fake,
            sleep: { duration in try await clock.sleep(duration) }
        )

        controller.write("same", concealed: true)
        fake.setString("same", forType: .string)
        await clock.resumeNext()
        await Task.yield()

        #expect(fake.value == "same")
        #expect(fake.clearCount == 1)
    }

    @Test func ordinaryClipboardCopyIsRetained() async {
        let fake = FakeClipboardPasteboard()
        let clock = ClipboardManualSleeper()
        let controller = ClipboardLifetimeController(
            pasteboard: fake,
            sleep: { duration in try await clock.sleep(duration) }
        )

        controller.write("ordinary", concealed: false)
        await Task.yield()

        #expect(fake.value == "ordinary")
        #expect(fake.concealed == false)
        #expect(fake.clearCount == 1)
    }

    @Test func replacingSecretCancelsOldExpiry() async {
        let fake = FakeClipboardPasteboard()
        let clock = ClipboardManualSleeper()
        let controller = ClipboardLifetimeController(
            pasteboard: fake,
            sleep: { duration in try await clock.sleep(duration) }
        )

        controller.write("first", concealed: true)
        await clock.waitForNext()
        controller.write("second", concealed: true)
        await clock.resumeNext()
        await Task.yield()

        #expect(fake.value == "second")
        #expect(fake.clearCount == 2)
    }
}

struct VaultFieldProjectionTests {
    @Test func aTolerantEntryIsStillMetadataOnly() throws {
        // A `version` the CLI cannot produce is a decode failure, not a zero.
        let data = Data(#"{"path":"work/github","field_count":0,"fields":[]}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(VaultEntryDetail.self, from: data)
        }
    }

    @Test func revealabilityComesFromTheServiceNotFromTheName() throws {
        let data = Data(#"{"path":"p","version":"v","field_count":2,"fields":[{"name":"password","kind":"object","revealable":false},{"name":"url","kind":"string","revealable":true}]}"#.utf8)
        let detail = try JSONDecoder().decode(VaultEntryDetail.self, from: data)
        #expect(detail.fields.first(where: { $0.name == "password" })?.isSensitive == true)
        #expect(detail.fields.first(where: { $0.name == "url" })?.isSensitive == false)
    }
}
#endif
