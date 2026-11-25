import Foundation
import Testing
import SymairaCLIRunner
@testable import SymBrainCore

/// D2 (design r9 §7.4): metadata reads and path search over the pinned binary,
/// with no value in any model.
///
/// The fixtures are real shell scripts run through the shared `CLIRunner`, so
/// the exact argv and the exit-code contract are exercised end to end; only the
/// binary provenance is faked.
struct VaultMetadataReadTests {

    // MARK: - Fixtures

    private static func pinned(_ binary: URL) -> VaultBinaryPin {
        scriptedVaultPin(binary)
    }

    private static func client(_ script: String, in directory: URL) throws -> (VaultClient, URL) {
        let binary = directory.appendingPathComponent("symvault")
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return (VaultClient(pin: pinned(binary)), directory.appendingPathComponent("args"))
    }

    private static func temporaryDirectory() throws -> URL {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static let fieldsJSON = """
    {"schema_version":1,"path":"work/github","version":"9f2c1d","field_count":3,\
    "fields":[{"name":"password","kind":"string","revealable":true},\
    {"name":"username","kind":"string","revealable":true},\
    {"name":"totp","kind":"totp","revealable":true}]}
    """

    // MARK: - access fields

    @Test func fieldsRunsTheAccessFieldsCommandAndDecodesMetadataOnly() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, argsFile) = try Self.client(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"\(directory.appendingPathComponent("args").path)\"\nprintf '%s' '\(Self.fieldsJSON)'\n",
            in: directory
        )

        let detail = try await client.fields(path: "work/github")

        #expect(detail.path == "work/github")
        #expect(detail.version == "9f2c1d")
        #expect(detail.fieldCount == 3)
        #expect(detail.fields.map(\.name) == ["password", "username", "totp"])
        #expect(detail.fields.map(\.kind) == ["string", "string", "totp"])
        let allRevealable = detail.fields.allSatisfy(\.revealable)
        #expect(allRevealable)
        #expect(detail.revealableFields.count == 3)
        // The sensitive rows sort first, then by name.
        #expect(detail.sortedFields.map(\.name) == ["password", "totp", "username"])

        let argv = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(argv == ["--color", "never", "access", "fields", "work/github", "--json"])
    }

    @Test func aMissingEntryIsReportedFromTheFieldsRead() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, _) = try Self.client(
            "#!/bin/sh\nprintf '%s' '{\"schema_version\":1,\"error\":{\"code\":\"entry_not_found\",\"exit_code\":2,\"message\":\"entry not found\"}}'\nexit 2\n",
            in: directory
        )

        await #expect(throws: CLIRunnerError.self) {
            _ = try await client.fields(path: "work/gone")
        }
    }

    @Test func anInvalidPathIsRejectedBeforeDispatch() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("invoked")
        let (client, _) = try Self.client("#!/bin/sh\ntouch \"\(marker.path)\"\n", in: directory)

        for path in ["/absolute", "trailing/", "a//b", "dot/../dot"] {
            await #expect(throws: CLIRunnerError.self) {
                _ = try await client.fields(path: path)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    /// The models have no member that could hold a value: a document that
    /// wrongly carries one is decoded into a shape that drops it.
    @Test func noDecodedModelExposesAValue() throws {
        let leaky = """
        {"schema_version":1,"path":"work/github","version":"9f2c1d","field_count":1,\
        "value":"hunter2","fields":[{"name":"password","kind":"string","revealable":true,\
        "value":"hunter2","length":7,"digest":"abc"}]}
        """
        let detail = try JSONDecoder().decode(VaultEntryDetail.self, from: Data(leaky.utf8))

        #expect(Self.strings(of: detail).contains("hunter2") == false)
        #expect(Self.strings(of: detail).contains("abc") == false)
        // The only members are the structural ones.
        #expect(Self.memberNames(of: VaultEntryDetail.self) == ["path", "version", "fieldCount", "fields"])
        #expect(Self.memberNames(of: VaultFieldDescriptor.self) == ["name", "kind", "revealable"])
    }

    // MARK: - delete

    @Test func deleteVerifiesAbsenceWithTheMetadataRead() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let argsFile = directory.appendingPathComponent("args")
        let (client, _) = try Self.client(
            """
            #!/bin/sh
            printf '%s\\n' "$@" >> "\(argsFile.path)"
            if [ "$3" = delete ]; then exit 0; fi
            if [ "$3" = access ] && [ "$4" = fields ]; then
              printf '%s' '{"schema_version":1,"error":{"code":"entry_not_found","exit_code":2,"message":"entry not found"}}'
              exit 2
            fi
            exit 1
            """,
            in: directory
        )

        let confirmation = try await client.delete(path: "work/gone")

        #expect(confirmation.confirmedAbsent)
        let calls = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(!calls.contains("get"))
        #expect(calls.contains("access"))
        #expect(calls.contains("fields"))
        #expect(calls.prefix(4) == ["--color", "never", "delete", "work/gone"])
    }

    @Test func aStillPresentEntryIsNotReportedAsDeleted() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, _) = try Self.client(
            """
            #!/bin/sh
            if [ "$3" = delete ]; then exit 0; fi
            printf '%s' '\(Self.fieldsJSON)'
            exit 0
            """,
            in: directory
        )

        await #expect(throws: CLIRunnerError.self) {
            _ = try await client.delete(path: "work/github")
        }
    }

    @Test func anUnverifiableDeleteIsAnErrorAndNotSuccess() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, _) = try Self.client(
            "#!/bin/sh\nif [ \"$3\" = delete ]; then exit 0; fi\nexit 3\n",
            in: directory
        )

        do {
            _ = try await client.delete(path: "work/item")
            Issue.record("an unverifiable deletion was reported as verified")
        } catch let error as CLIRunnerError {
            guard case .invalidJSON(let description) = error else {
                Issue.record("wrong error: \(error)")
                return
            }
            #expect(description.contains("absence verification failed"))
        }
    }

    // MARK: - search --scope paths

    @Test func searchRunsThePathScopeAndDecodesMatches() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let argsFile = directory.appendingPathComponent("args")
        let (client, _) = try Self.client(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"\(argsFile.path)\"\nprintf '%s' '{\"matches\":[{\"path\":\"work/github\"},{\"path\":\"work/gitlab\",\"fields\":[\"username\"]}]}'\n",
            in: directory
        )

        let matches = try await client.searchPaths(query: "git")

        #expect(matches.map(\.path) == ["work/github", "work/gitlab"])
        #expect(matches.map(\.title) == ["github", "gitlab"])
        let argv = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(argv == ["--color", "never", "search", "git", "--scope", "paths", "--output", "json"])
        #expect(!argv.contains("find"))
    }

    @Test func anEmptySearchResultIsNoMatchRatherThanAFailure() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, _) = try Self.client(
            "#!/bin/sh\nprintf 'No matches found\\n' >&2\nexit 0\n",
            in: directory
        )

        let matches = try await client.searchPaths(query: "nothing")
        #expect(matches.isEmpty)
    }

    @Test func aFailedSearchSurfacesItsExitCode() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, _) = try Self.client("#!/bin/sh\nexit 4\n", in: directory)

        await #expect(throws: CLIRunnerError.self) {
            _ = try await client.searchPaths(query: "git")
        }
    }

    // MARK: - create (metadata confirmation, no value readback)

    @Test func createConfirmsThroughTheMetadataRead() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let argsFile = directory.appendingPathComponent("args")
        let (client, _) = try Self.client(
            """
            #!/bin/sh
            printf '%s\\n' "$@" >> "\(argsFile.path)"
            if [ "$3" = add ]; then cat >/dev/null; exit 0; fi
            if [ "$3" = access ] && [ "$4" = fields ]; then printf '%s' '\(Self.fieldsJSON)'; exit 0; fi
            exit 1
            """,
            in: directory
        )

        let confirmation = try await client.create(path: "work/github", value: "fixture")

        #expect(confirmation.confirmedPath == "work/github")
        #expect(confirmation.confirmedFieldCount == 3)
        let calls = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(!calls.contains("get"))
    }

    // MARK: - pin refusals

    @Test func aMissingBinaryThrowsInsteadOfFallingBack() async {
        let client = VaultClient(pin: VaultBinaryPin(candidates: ["/definitely/not/here/symvault"]))
        await #expect(throws: VaultBinaryError.missing) {
            _ = try await client.fields(path: "work/github")
        }
        #expect(client.isInstalled == false)
        #expect(await client.availability() == .missing)
    }

    @Test func aRejectedBinaryThrowsAndIsNotRetried() async {
        let pin = VaultBinaryPin(
            candidates: ["/pinned/symvault"],
            isExecutable: { _ in true },
            resolveRealPath: { _ in "/resolved/symvault" },
            signatureChainValid: { _ in true },
            probe: { _ in VaultPinProbe(requirementSatisfied: true, teamIdentifier: "OTHERTEAM9", identifier: "symvault") }
        )
        let client = VaultClient(pin: pin)
        #expect(client.pinnedBinary() == nil)
        #expect(client.binaryRefusal() == .wrongTeam(actual: "OTHERTEAM9"))
        await #expect(throws: VaultBinaryError.rejected(.wrongTeam(actual: "OTHERTEAM9"))) {
            _ = try await client.searchPaths(query: "git")
        }
        if case .failed(let message) = await client.availability() {
            #expect(message.contains("not accepted"))
        } else {
            Issue.record("a rejected binary must not report .missing or .ready")
        }
    }

    // MARK: - Reflection helpers

    private static func memberNames(of type: Any.Type) -> [String] {
        Mirror(reflecting: instance(of: type)).children.compactMap(\.label)
    }

    private static func instance(of type: Any.Type) -> Any {
        if type == VaultEntryDetail.self {
            return VaultEntryDetail(path: "", version: "", fieldCount: 0, fields: [])
        }
        return VaultFieldDescriptor(name: "", kind: "", revealable: false)
    }

    /// Every string reachable through Mirror, so a value cannot hide in a
    /// nested member.
    private static func strings(of value: Any, depth: Int = 0) -> [String] {
        guard depth < 4 else { return [] }
        var found: [String] = []
        let mirror = Mirror(reflecting: value)
        if let text = value as? String { found.append(text) }
        for child in mirror.children {
            found += strings(of: child.value, depth: depth + 1)
        }
        return found
    }
}
