import Foundation
import Synchronization
import Testing
import SymairaCLIRunner
@testable import SymBrainCore

struct VaultDesktopAccessTests {
    static let path = "work/fixture"
    static let version = "0000000000000001"
    static let nextVersion = "0000000000000002"
    static let copyID = "1234567890abcdef"
    static let canary = "DESKTOP-FIXTURE-CANARY-never-log-271"
    typealias Metadata = VaultValueReleaseTests.MetadataClient
    typealias Handshake = VaultValueReleaseTests.EnabledHandshake
    typealias Logger = VaultValueReleaseTests.RecordingLogger

    struct Invocation: Equatable, Sendable {
        var arguments: [String]
        var stdin: Data?
        var timeout: Double
    }

    enum Reply: Sendable {
        case result(CLIResult)
        case commandResult(@Sendable ([String]) -> CLIResult)
        case failure(VaultValueError)
        case cancelled
    }

    final class Runner: VaultBoundValueRunning, VaultPinnedRunning {
        private struct State: Sendable {
            var calls: [Invocation] = []
            var replies: [Reply]
        }
        private let state: Mutex<State>
        private let beforeReply: @Sendable () async throws -> Void
        init(_ replies: [Reply], beforeReply: @escaping @Sendable () async throws -> Void = {}) {
            state = Mutex(State(replies: replies))
            self.beforeReply = beforeReply
        }
        var calls: [Invocation] { state.withLock { $0.calls } }

        func run(binary: VaultPinnedBinary, arguments: [String], timeout: Double) async throws -> CLIResult {
            try await run(binary: binary, arguments: arguments, stdin: nil, timeout: timeout)
        }

        func run(binary: VaultPinnedBinary, arguments: [String], stdin: Data?, timeout: Double) async throws -> CLIResult {
            let reply = state.withLock { state in
                state.calls.append(Invocation(arguments: arguments, stdin: stdin, timeout: timeout))
                return state.replies.isEmpty ? nil : state.replies.removeFirst()
            }
            try await beforeReply()
            switch reply {
            case .result(let result): return result
            case .commandResult(let reply): return reply(arguments)
            case .failure(let error): throw error
            case .cancelled: throw CancellationError()
            case nil: Issue.record("Unexpected vault command"); throw VaultValueError.invalidResponse
            }
        }
    }

    @MainActor final class Clock {
        var elapsed = ContinuousClock.now
        var wall = Date(timeIntervalSince1970: 1_800_000_000)
    }

    static func detail() -> VaultEntryDetail {
        VaultEntryDetail(path: path, version: version, fieldCount: 3,
                         fields: ["password", "url", "username"].map { VaultFieldDescriptor(name: $0, kind: "string", revealable: true) })
    }

    static func result(_ payload: String, exit: Int32 = 0, truncated: Bool = false) -> Reply {
        .result(CLIResult(stdout: Data(payload.utf8), stderr: Data(canary.utf8), exitCode: exit, isTruncated: truncated))
    }

    static func reveal(_ field: String) -> Reply {
        result("""
        {"schema_version":1,"path":"\(path)","field":"\(field)","version":"\(version)","value":"\(canary)"}
        """)
    }

    static func write(_ field: String?, path: String = path, version: String = nextVersion, count: Int = 3) -> Reply {
        let fieldMember = field.map { ",\"field\":\"\($0)\"" } ?? ""
        return result("""
        {"schema_version":1,"ok":true,"verified":true,"path":"\(path)","version":"\(version)","field_count":\(count)\(fieldMember),"value":"\(canary)"}
        """)
    }

    static func refusal(_ code: String, exit: Int32) -> Reply {
        result("{\"error\":{\"code\":\"\(code)\",\"message\":\"\(canary)\"}}", exit: exit)
    }

    @MainActor static func model(
        client: VaultValueClient, metadata: Metadata, handshake: any VaultAccessChecking = Handshake(),
        clock: Clock = Clock(), recovery: VaultCopyRecovery = VaultCopyRecovery(), logger: Logger = Logger()
    ) async -> VaultViewModel {
        let model = VaultViewModel(client: metadata, handshake: handshake, clipboardWriter: { _, _ in
            Issue.record("Vault value path attempted an app pasteboard write")
        }, valueClient: client, writeClient: client, copyClient: client, presenceClient: client,
            copyRecovery: recovery, valueLogger: logger, valueClock: { clock.elapsed })
        model.availability = metadata.locked ? .locked : .ready
        await model.refreshValueAccess()
        if !metadata.locked { await model.select(path: path) }
        return model
    }

    static func status(_ features: String?, gate: String = "required") -> Reply {
        let member = features.map { "\"features\":\($0)," } ?? ""
        return result("""
        {"schema_version":1,"value_gate":"\(gate)","approval":"touch_id",\(member)"capabilities":["fields","reveal","copy","totp","set","create"]}
        """)
    }

    @MainActor @Test func advertisedTokenIsPrivateAndPersistedBeforeEachDispatch() async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let persisted = Mutex<[String]>([])
        let statusRunner = Runner([Self.status("[\"future_feature\",\"clipboard_recovery_token\"]")])
        let pin = VaultValueReleaseTests.acceptingPin()
        let receipt = Self.result("""
        {"schema_version":1,"path":"\(Self.path)","field":"password","version":"\(Self.version)","ttl":30,"copy_id":"\(Self.copyID)","expires_at":1800000030,"clearer":true}
        """)
        let runner = Runner([receipt, receipt]) {
            let marker = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            #expect(marker?["inFlightAt"] != nil)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
            let candidate = try #require(marker?["recoveryToken"] as? String, "No recovery token was saved before dispatch")
            #expect(candidate.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil)
            persisted.withLock { $0.append(candidate) }
        }
        let client = VaultValueClient(pin: pin, runner: runner)
        let logger = Logger()
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()),
                                     handshake: VaultAccessHandshake(pin: pin, runner: statusRunner),
                                     recovery: VaultCopyRecovery(file: file), logger: logger)
        for _ in 0..<2 {
            await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
            let saved = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
            #expect(saved == ["copyID": Self.copyID])
        }
        let issued = persisted.withLock { $0 }
        #expect(issued.count == 2 && Set(issued).count == 2)
        for (call, candidate) in zip(runner.calls, issued) {
            let expected = ["--color", "never", "access", "copy", Self.path, "--field", "password",
                            "--expect-version", Self.version, "--ttl", "30s", "--timeout", "60s",
                            "--recovery-token", candidate, "--json"]
            let exact = call.arguments == expected && call.stdin == nil && call.timeout == 70
            #expect(exact, "Copy did not use the exact persisted attempt token")
            let leaked = (logger.messages + [String(describing: model.copyReceipt)]).joined().contains(candidate)
            #expect(!leaked)
        }
    }

    @MainActor @Test func copyUsesBoundCLIAndRelaunchQueriesOnlyItsReceipt() async throws {
        let runner = Runner([Self.result("""
            {"schema_version":1,"path":"\(Self.path)","field":"password","version":"\(Self.version)","ttl":30,"copy_id":"\(Self.copyID)","expires_at":1800000030,"clearer":true,"value":"\(Self.canary)"}
            """), Self.result("""
            {"schema_version":1,"copy_id":"\(Self.copyID)","cleared":false,"code":"clipboard_not_ours"}
            """, exit: 1)])
        let client = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: runner)
        let logger = Logger()
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let firstLaunch = VaultCopyRecovery(file: file)
        let disabled = await Self.model(client: client, metadata: Metadata(Self.detail()),
                                        handshake: Handshake(capabilities: [.fields, .reveal, .totp, .set, .create]))
        #expect(!disabled.canCopyValue)
        await disabled.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        #expect(runner.calls.isEmpty)

        let model = await Self.model(client: client, metadata: Metadata(Self.detail()), recovery: firstLaunch, logger: logger)
        #expect(model.canCopyValue)
        await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        let receipt = try #require(model.copyReceipt)
        #expect(receipt.copyID == Self.copyID)
        #expect(receipt.expiresAt == Date(timeIntervalSince1970: 1_800_000_030))
        #expect(receipt.clearerStarted)
        let saved = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
        #expect(saved == ["copyID": Self.copyID])
        #expect(model.visibleValue == nil)
        #expect(runner.calls.count == 1) // owns a detached clearer; no client timer/re-query
        let relaunch = VaultCopyRecovery(file: file)
        #expect(!relaunch.hasUnconfirmedCopy)
        await relaunch.recoverOnLaunch(using: client)
        await relaunch.recoverOnLaunch(using: client)
        #expect(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file)).isEmpty)
        #expect(runner.calls.map(\.arguments) == [
            ["--color", "never", "access", "copy", Self.path, "--field", "password", "--expect-version", Self.version, "--ttl", "30s", "--timeout", "60s", "--json"],
            ["--color", "never", "access", "clipboard-clear", "--copy-id", Self.copyID, "--json"]
        ])
        #expect(runner.calls.allSatisfy { $0.stdin == nil && $0.timeout == 70 })
        #expect(!(logger.messages.joined() + String(describing: receipt)).contains(Self.canary))
    }

    @MainActor @Test(arguments: [false, true])
    func preReceiptInterruptionPersistsTimestampAndWarnsWithoutClearingLatest(clearerStarted: Bool) async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let copiedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let published = Mutex<Bool?>(nil)
        let runner = Runner([Self.result("""
            {"schema_version":1,"path":"\(Self.path)","field":"password","version":"\(Self.version)","ttl":30,"copy_id":"\(Self.copyID)","expires_at":1800000030,"clearer":\(clearerStarted)}
            """)]) {
            // Simulate the CLI's write and clearer-spawn outcome. Block the
            // receipt until the app is interrupted; no real pasteboard is used.
            let marker = try JSONDecoder().decode([String: Date].self, from: Data(contentsOf: file))
            #expect(marker == ["inFlightAt": copiedAt])
            published.withLock { $0 = clearerStarted }
            try await Task.sleep(for: .seconds(15))
        }
        let pin = VaultValueReleaseTests.acceptingPin()
        let client = VaultValueClient(pin: pin, runner: runner)
        let first = VaultCopyRecovery(file: file, wallNow: { copiedAt })
        let handshake = VaultAccessHandshake(pin: pin, runner: Runner([Self.status(nil)]))
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()), handshake: handshake, recovery: first)
        let request = Task { await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version) }
        defer { request.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while published.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(published.withLock { $0 } == clearerStarted)
        #expect(model.copyReceipt == nil)
        // Read only durable state, before any in-memory cancellation handling.
        let relaunched = VaultCopyRecovery(file: file)
        #expect(relaunched.hasUnconfirmedCopy)
        await relaunched.recoverOnLaunch(using: client)
        await relaunched.recoverOnLaunch(using: client)
        #expect(runner.calls.count == 1) // no unsafe newest-record clear, even on repeated launch hooks
        #expect(relaunched.hasUnconfirmedCopy)
        request.cancel()
        await request.value
        #expect(model.copyReceipt == nil)
    }

    @MainActor @Test(arguments: [false, true])
    func copyDoesNotSpawnIfItsMarkerCannotBePersisted(advertised: Bool) async throws {
        let file = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let recovery = VaultCopyRecovery(file: file.appendingPathComponent("copy-state.json"))
        let runner = Runner([])
        let pin = VaultValueReleaseTests.acceptingPin()
        let client = VaultValueClient(pin: pin, runner: runner)
        let handshake = VaultAccessHandshake(pin: pin, runner: Runner([Self.status(advertised ? Self.features : nil)]))
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()), handshake: handshake, recovery: recovery)
        await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        #expect(runner.calls.isEmpty)
        #expect(model.copyReceipt == nil)
        #expect(model.errorMessage == "Copy did not start because clipboard recovery could not be saved.")
    }

    static let features = "[\"clipboard_recovery_token\"]"

    enum RecoveryResult: CaseIterable, Sendable {
        case cleared, foreign, youngMiss, secondMiss, lateMiss, pasteboardUnavailable, writeFailed
        case invalidToken, conflictingFlags, unknownSchema, truncated, noFeature

        func reply(echoing token: String) -> Reply {
            switch self {
            case .cleared, .foreign:
                let code = self == .foreign ? ",\"code\":\"clipboard_not_ours\"" : ""
                return VaultDesktopAccessTests.result("""
                {"schema_version":1,"copy_id":"\(VaultDesktopAccessTests.copyID)","cleared":\(self == .cleared),"ignored":"\(token)"\(code)}
                """, exit: self == .cleared ? 0 : 1)
            case .youngMiss, .secondMiss, .lateMiss:
                return Self.error("copy_not_found", 2, token)
            case .pasteboardUnavailable:
                return Self.error("pasteboard_unavailable", 1, token)
            case .writeFailed:
                return Self.error("write_failed", 1, token)
            case .invalidToken:
                return Self.error("invalid_value", 2, token)
            case .conflictingFlags:
                return Self.error("invalid_value", 9, token)
            case .unknownSchema:
                return Self.error("copy_not_found", 2, token, schema: 2)
            case .truncated:
                return VaultDesktopAccessTests.result(token, truncated: true)
            case .noFeature:
                return .failure(.invalidResponse) // Must not be called.
            }
        }

        static func error(_ code: String, _ exit: Int32, _ token: String, schema: Int = 1) -> Reply {
            .result(errorResult(code, exit, token, schema: schema))
        }

        static func errorResult(_ code: String, _ exit: Int32, _ token: String, schema: Int = 1) -> CLIResult {
            CLIResult(
                stdout: Data("""
                {"schema_version":\(schema),"error":{"code":"\(code)","exit_code":\(exit),"message":"\(token)"}}
                """.utf8), stderr: Data(token.utf8), exitCode: exit, isTruncated: false
            )
        }
    }

    @MainActor @Test(arguments: RecoveryResult.allCases)
    func relaunchRecoversOnlyThePersistedAttemptAndSettlesByOutcome(outcome: RecoveryResult) async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let copyTime = Date(timeIntervalSince1970: 1_800_000_000)
        let first = VaultCopyRecovery(file: file, wallNow: { copyTime })
        let candidate = try #require(try first.beginCopy(supportsRecoveryToken: true))
        first.finishCopy()
        let pin = VaultValueReleaseTests.acceptingPin()
        let after = copyTime.addingTimeInterval(outcome == .lateMiss ? 70 : 69)
        let sequences: [RecoveryResult] = switch outcome {
        case .youngMiss: [.youngMiss, .cleared]
        case .secondMiss: [.youngMiss, .secondMiss]
        case .pasteboardUnavailable, .writeFailed, .invalidToken, .conflictingFlags, .unknownSchema, .truncated, .noFeature:
            [outcome, .cleared]
        default: [outcome]
        }
        for answer in sequences {
            let statusRunner = Runner([Self.status(answer == .noFeature ? nil : Self.features, gate: "off")])
            let handshake = VaultAccessHandshake(pin: pin, runner: statusRunner)
            let runner = Runner(answer == .noFeature ? [] : [answer.reply(echoing: candidate)])
            let client = VaultValueClient(pin: pin, runner: runner)
            let relaunched = VaultCopyRecovery(file: file, wallNow: { after })
            #expect(!relaunched.hasUnconfirmedCopy) // No warning while recovery is pending.
            await relaunched.recoverOnLaunch(using: client, handshake: handshake)
            await relaunched.recoverOnLaunch(using: client, handshake: handshake)
            #expect(statusRunner.calls.map(\.arguments) == [["--color", "never", "access", "status", "--json"]])
            let exact = runner.calls == (answer == .noFeature ? [] : [Invocation(
                arguments: ["--color", "never", "access", "clipboard-clear", "--recovery-token", candidate, "--json"],
                stdin: nil, timeout: 70
            )])
            #expect(exact, "Expected one exact token clear or no clear on feature absence")
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            switch answer {
            case .cleared, .foreign, .lateMiss, .secondMiss:
                #expect(saved?.isEmpty == true)
                #expect(!relaunched.hasUnconfirmedCopy)
            case .youngMiss:
                let retained = saved?["recoveryToken"] as? String == candidate
                #expect(retained)
                #expect(saved?["retriedNotFound"] as? Bool == true)
                #expect(!relaunched.hasUnconfirmedCopy)
            default:
                let retained = saved?["recoveryToken"] as? String == candidate
                #expect(retained)
                #expect(saved?["retriedNotFound"] == nil)
                #expect(relaunched.hasUnconfirmedCopy)
            }
        }
        let noCommands = Runner([])
        let cleanLaunch = VaultCopyRecovery(file: file)
        await cleanLaunch.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: noCommands),
                                          handshake: VaultAccessHandshake(pin: pin, runner: noCommands))
        #expect(noCommands.calls.isEmpty)
        #expect(!cleanLaunch.hasUnconfirmedCopy)
    }

    @MainActor @Test func recoveryTokenNeverSurfacesInCopyFailureOrClearError() async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        // The wrong entry/CLI might echo an argument in an unknown error code,
        // its message or stderr. Exercise each boundary without logging a token.
        let pin = VaultValueReleaseTests.acceptingPin()
        let logger = Logger()
        let capture = Mutex<String?>(nil)
        let runner = Runner([.commandResult { args in
            guard let flag = args.firstIndex(of: "--recovery-token"), flag + 1 < args.count else {
                Issue.record("Feature-enabled copy did not dispatch a recovery token")
                return RecoveryResult.errorResult("unexpected", 9, Self.canary)
            }
            let candidate = args[flag + 1]
            capture.withLock { $0 = candidate }
            return RecoveryResult.errorResult(candidate, 9, candidate)
        }])
        let copyClient = VaultValueClient(pin: pin, runner: runner)
        let model = await Self.model(client: copyClient, metadata: Metadata(Self.detail()),
                                     handshake: VaultAccessHandshake(pin: pin, runner: Runner([Self.status(Self.features)])),
                                     recovery: VaultCopyRecovery(file: file), logger: logger)
        await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        let candidate = try #require(capture.withLock { $0 })
        let presentation = [model.errorMessage, model.errorDetail, model.statusMessage].compactMap { $0 } + logger.messages
        let surfaced = presentation.joined().contains(candidate)
        #expect(!surfaced)
        #expect(model.copyReceipt == nil)
        let errors = Runner([RecoveryResult.error(candidate, 9, candidate), RecoveryResult.error("recovery_token_reused", 9, candidate)])
        let errorClient = VaultValueClient(pin: pin, runner: errors)
        for code in ["unknown_error", "recovery_token_reused"] {
            do {
                _ = try await errorClient.copy(path: Self.path, field: "password", version: Self.version,
                                               profile: nil, recoveryToken: candidate)
                Issue.record("Expected a code-only copy failure")
            } catch {
                let leaked = String(reflecting: error).contains(candidate)
                #expect(!leaked)
                #expect((error as? VaultValueError)?.code == code)
            }
        }
        let clearClient = VaultValueClient(pin: pin, runner: Runner([RecoveryResult.error(candidate, 9, candidate)]))
        do {
            _ = try await clearClient.clipboardClear(recoveryToken: candidate, profile: nil)
            Issue.record("Expected a code-only recovery failure")
        } catch {
            let leaked = String(reflecting: error).contains(candidate)
            #expect(!leaked)
            #expect((error as? VaultValueError)?.code == "unknown_error")
        }
    }

    @MainActor @Test func editorStartsEmptyAndWritesOnlyChangesWithChainedReceipts() async throws {
        let finalVersion = "0000000000000003"
        let runner = Runner([Self.reveal("username"), Self.write("password"), Self.write("url", version: finalVersion)])
        let client = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: runner)
        let metadata = Metadata(Self.detail())
        let logger = Logger()
        let model = await Self.model(client: client, metadata: metadata, logger: logger)
        var draft = VaultEditDraft()
        #expect(draft.changedFields.isEmpty)
        for field in ["username", "url", "password"] {
            #expect(draft[field] == nil)
            #expect(model.revealedForEditing(field) == nil)
        }
        model.requestReveal(path: Self.path, field: "username", forEditing: true)
        let deadline = ContinuousClock.now + .seconds(3)
        while model.isAwaitingValue, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(model.revealedForEditing("username") == Self.canary)
        #expect(model.revealedForEditing("url") == nil)
        #expect(model.visibleReadValue == nil)
        draft.change(Self.canary, field: "username", revealed: model.revealedForEditing("username"))
        draft.change(Self.canary + "\r\n", field: "password", revealed: nil)
        draft.change(Self.canary + "-url", field: "url", revealed: nil)
        #expect(draft.changedFields == ["password", "url"])
        #expect(await model.saveEdits(path: Self.path, version: Self.version, draft: draft))
        #expect(model.detail?.version == finalVersion)
        #expect(metadata.fieldReads == 1) // only initial selection, never after receipt
        #expect(model.visibleValue == nil)
        #expect(runner.calls.map(\.arguments) == [
            ["--color", "never", "access", "reveal", Self.path, "--field", "username", "--expect-version", Self.version, "--timeout", "60s", "--json"],
            ["--color", "never", "access", "set", Self.path, "--field", "password", "--expect-version", Self.version, "--json"],
            ["--color", "never", "access", "set", Self.path, "--field", "url", "--expect-version", Self.nextVersion, "--json"]
        ])
        #expect(runner.calls.map(\.stdin) == [nil, Data((Self.canary + "\r\n\r\n").utf8), Data((Self.canary + "-url\r\n").utf8)])
        #expect(!logger.messages.joined().contains(Self.canary))
    }

    @MainActor @Test func conflictStopsRemainingWritesAndNeverLeaksCLIProse() async {
        let runner = Runner([Self.refusal("entry_changed", exit: 6)])
        let client = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: runner)
        let logger = Logger()
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()), logger: logger)
        var draft = VaultEditDraft()
        draft.change(Self.canary, field: "password", revealed: nil)
        draft.change(Self.canary, field: "url", revealed: nil)
        #expect(!(await model.saveEdits(path: Self.path, version: Self.version, draft: draft)))
        #expect(runner.calls.count == 1)
        #expect(model.detail?.version == Self.version)
        #expect(model.errorMessage?.contains("This credential changed") == true)
        #expect(!([model.errorMessage, model.errorDetail].compactMap { $0 } + logger.messages).joined().contains(Self.canary))
    }

    @MainActor @Test func clearRequiresCurrentConfirmationAndCreateUsesOnlyJSONStdin() async throws {
        let created = "work/new-fixture"
        let runner = Runner([Self.write("url", count: 2), Self.write(nil, path: created, count: 2)])
        let client = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: runner)
        let metadata = Metadata(Self.detail())
        let model = await Self.model(client: client, metadata: metadata)
        model.beginClear(path: Self.path, field: "url", version: Self.version)
        let dismissed = try #require(model.clearIntent)
        #expect(runner.calls.isEmpty)
        model.dismissClear()
        #expect(!(await model.confirmClear(dismissed)))
        #expect(runner.calls.isEmpty)
        model.beginClear(path: Self.path, field: "url", version: Self.version)
        let accepted = try #require(model.clearIntent)
        #expect(await model.confirmClear(accepted))
        #expect(model.detail?.fields.map(\.name) == ["password", "username"])
        #expect(model.detail?.version == Self.nextVersion)
        #expect(model.clearIntent == nil)
        let values = ["url": Self.canary + "-url", "username": Self.canary]
        #expect(await model.createEntry(path: created, values: values))
        #expect(model.detail?.fields.map(\.name) == ["url", "username"])
        #expect(model.entries.map(\.path) == [created])
        #expect(metadata.fieldReads == 1)
        #expect(runner.calls.map(\.arguments) == [
            ["--color", "never", "access", "set", Self.path, "--field", "url", "--clear", "--expect-version", Self.version, "--json"],
            ["--color", "never", "access", "create", created, "--json"]
        ])
        #expect(runner.calls[0].stdin == nil)
        let data = try #require(runner.calls[1].stdin)
        #expect(try JSONDecoder().decode([String: String].self, from: data) == values)
        #expect(!String(describing: model.detail).contains(Self.canary))
    }

    @MainActor @Test func rollingBudgetDoesNotSpawnFourthOrRetryTerminalOutcomes() async {
        let runner = Runner([Self.refusal("approval_denied", exit: 3), .cancelled, .failure(.timeout), Self.reveal("password")])
        let client = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: runner)
        let clock = Clock()
        let logger = Logger()
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()), clock: clock, logger: logger)
        for expectedCount in 1...3 {
            await model.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
            #expect(runner.calls.count == expectedCount)
            #expect(!model.isAwaitingValue)
            #expect(model.visibleValue == nil)
            clock.elapsed += .seconds(10)
        }
        #expect(model.valueControlReason(.reveal) == VaultRequestBudget.limitReason)
        clock.elapsed += .seconds(29)
        await model.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(runner.calls.count == 3)
        #expect(model.rateLimited)
        #expect(!model.isAwaitingValue)
        clock.elapsed += .seconds(1)
        #expect(model.valueControlReason(.reveal) == nil)
        #expect(runner.calls.count == 3) // no queue, even after admission opens
        await model.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(runner.calls.count == 4)
        #expect(model.visibleReadValue?.text == Self.canary)
        #expect(!logger.messages.joined().contains(Self.canary))
    }

    @MainActor @Test func wallRollbackChangesRecoveryClockButCannotExtendDisclosure() async {
        let clock = Clock()
        let runner = Runner([Self.reveal("password")])
        let client = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: runner)
        let recovery = VaultCopyRecovery(storedID: nil, wallNow: { clock.wall }) { _ in }
        let receipt = VaultCopyReceipt(copyID: Self.copyID, expiresAt: clock.wall.addingTimeInterval(10), clearerStarted: false)
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()), clock: clock, recovery: recovery)
        await model.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)
        #expect(recovery.fallbackDelay(for: receipt) == 10)
        clock.elapsed += .seconds(29)
        clock.wall.addTimeInterval(-3600)
        #expect(recovery.fallbackDelay(for: receipt) == 30) // app's wall consumer observed rollback
        model.valueClockDidTick()
        #expect(model.visibleReadValue?.text == Self.canary)
        clock.elapsed += .seconds(1)
        model.valueClockDidTick()
        #expect(model.visibleValue == nil)
        #expect(runner.calls.count == 1)
    }

    @MainActor @Test(arguments: [false, true], [false, true])
    func unlockBindsStdinToPresenceAndClearsTypedInput(presence: Bool, failure: Bool) async {
        let pin = VaultValueReleaseTests.acceptingPin()
        let direct = Mutex<[Invocation]>([])
        let typed = VaultClient(pin: pin) { executable, args, input, timeout in
            #expect(executable.path == "/pinned/symvault")
            direct.withLock { $0.append(Invocation(arguments: args, stdin: input, timeout: timeout)) }
            if failure { throw CLIRunnerError.executionFailed(code: 1, fullStderr: Self.canary) }
            return Data()
        }
        let status = Handshake(presence: presence)
        let runner = Runner([Self.result(Self.canary, exit: failure ? 1 : 0)])
        let client = VaultValueClient(pin: pin, runner: runner)
        let metadata = Metadata(Self.detail())
        metadata.locked = true
        metadata.unlockCommand = { passphrase, ttl, profile in
            try await typed.unlock(passphrase: passphrase, ttl: ttl, profile: profile)
            metadata.locked = false
        }
        defer { metadata.unlockCommand = nil }
        let model = await Self.model(client: client, metadata: metadata, handshake: status)
        #expect(model.presenceConfigured == presence)
        #expect((model.unlockReason == nil) == presence)
        model.passphrase = presence ? "" : Self.canary
        #expect(model.unlockReason == nil)
        await model.unlock()
        #expect(model.passphrase.isEmpty)
        #expect(!model.isUnlocking)
        #expect((model.errorMessage != nil) == failure)
        #expect(![model.errorMessage, model.errorDetail, model.statusMessage].compactMap { $0 }.joined().contains(Self.canary))
        let args = ["--color", "never", "unlock", "--ttl", "15m", "--no-pipe-warning"]
        if presence {
            #expect(runner.calls == [Invocation(arguments: args, stdin: nil, timeout: 70)])
            #expect(direct.withLock { $0.isEmpty })
        } else {
            #expect(runner.calls.isEmpty)
            #expect(direct.withLock { $0 } == [Invocation(arguments: args, stdin: Data((Self.canary + "\n").utf8), timeout: 60)])
        }
    }

    @Test func presenceConfigurationRequiresExplicitPassphraseSlotsNotApprovalMethod() throws {
        for (keychain, expected) in [("{}", false), ("{\"passphrase_presence\":\"absent\",\"presence_slots\":0}", false),
                                     ("{\"passphrase_presence\":\"migrated\",\"presence_slots\":true}", false),
                                     ("{\"passphrase_presence\":\"migrated\",\"presence_slots\":2}", true)] {
            let data = Data("{\"schema_version\":1,\"value_gate\":\"required\",\"approval\":\"touch_id\",\"keychain\":\(keychain)}".utf8)
            #expect(try VaultAccessStatus.parse(data).presenceConfigured == expected)
        }
    }

    @Test func agentDecisionHasNoValueOperationOrResultEvenIfResponseContainsCanary() async throws {
        let calls = Mutex<[Invocation]>([])
        let id = "apr-123456789abc"
        let client = VaultClient(pin: VaultValueReleaseTests.acceptingPin()) { _, args, input, timeout in
            calls.withLock { $0.append(Invocation(arguments: args, stdin: input, timeout: timeout)) }
            if args.contains("--deny") { throw CLIRunnerError.executionFailed(code: 1, fullStderr: Self.canary) }
            return Data("{\"outcome\":{\"id\":\"\(id)\",\"status\":\"approved\",\"value\":\"\(Self.canary)\"},\"value\":\"\(Self.canary)\"}".utf8)
        }
        let outcome = try await client.approvalDecide(id: id, approve: true)
        #expect(outcome.id == id && outcome.status == "approved")
        #expect(!String(reflecting: outcome).contains(Self.canary))
        do {
            _ = try await client.approvalDecide(id: id, approve: false)
            Issue.record("A CLI failure must not be published as a denial receipt")
        } catch {
            #expect(!String(reflecting: error).contains(Self.canary))
        }
        #expect(calls.withLock { $0 } == ["--approve", "--deny"].map { decision in
            Invocation(arguments: ["--color", "never", "approval", "decide", id, decision, "--output", "json"], stdin: nil, timeout: 30)
        })
    }
}
