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
        let targetReply: Mutex<CLIResult>
        init(_ replies: [Reply], targetReply: CLIResult = VaultDesktopAccessTests.targetResult(),
             beforeReply: @escaping @Sendable () async throws -> Void = {}) {
            state = Mutex(State(replies: replies))
            self.targetReply = Mutex(targetReply)
            self.beforeReply = beforeReply
        }
        private static func isTargetLookup(_ args: [String]) -> Bool { args.suffix(3) == ["auth", "status", "--json"] }
        var calls: [Invocation] { state.withLock { $0.calls.filter { !Self.isTargetLookup($0.arguments) } } }
        var targetCalls: [Invocation] { state.withLock { $0.calls.filter { Self.isTargetLookup($0.arguments) } } }

        func run(binary: VaultPinnedBinary, arguments: [String], timeout: Double) async throws -> CLIResult {
            try await run(binary: binary, arguments: arguments, stdin: nil, timeout: timeout)
        }

        func run(binary: VaultPinnedBinary, arguments: [String], stdin: Data?, timeout: Double) async throws -> CLIResult {
            if Self.isTargetLookup(arguments) {
                state.withLock { $0.calls.append(Invocation(arguments: arguments, stdin: stdin, timeout: timeout)) }
                return targetReply.withLock { $0 }
            }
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

    // Fake runners only; use an existing directory so production realpath is exercised.
    static var originalVault: String { symBrainTestTemporaryDirectory().path }
    static var originalTarget: VaultClipboardTarget { VaultClipboardTarget(vaultPath: originalVault, profile: nil) }
    static var scopedArgs: [String] { ["--color", "never", "--vault", originalVault] }
    static let targetArgs = ["--color", "never", "auth", "status", "--json"]

    static func targetResult(_ vault: String = originalVault) -> CLIResult {
        CLIResult(stdout: Data("""
        {"cache":{"backend":"memory","persistent":false,"message":"fixture"},"keyringHealth":"unavailable","method":"passphrase","touchIDAvailable":false,"vault":"\(vault)"}
        """.utf8), stderr: Data(), exitCode: 0, isTruncated: false)
    }

    static func state(_ file: URL) throws -> ([String: Any], [[String: Any]]) {
        let state = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let pending = try #require(state["pending"] as? [[String: Any]])
        return (state, pending)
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
            let (_, pending) = try Self.state(file)
            let marker = try #require(pending.last)
            #expect(marker["inFlightAt"] != nil)
            #expect((marker["target"] as? [String: String])?["vaultPath"] == Self.originalVault)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
            let candidate = try #require(marker["recoveryToken"] as? String, "No recovery token was saved before dispatch")
            #expect(candidate.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil)
            persisted.withLock { $0.append(candidate) }
        }
        let client = VaultValueClient(pin: pin, runner: runner)
        let logger = Logger()
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()),
                                     handshake: VaultAccessHandshake(pin: pin, runner: statusRunner),
                                     recovery: VaultCopyRecovery(file: file), logger: logger)
        var priorReceipts: [String] = []
        for count in 1...2 {
            await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
            let (_, saved) = try Self.state(file)
            #expect(saved.count == count)
            #expect(saved.allSatisfy { $0["copyID"] as? String == Self.copyID && $0["recoveryToken"] == nil })
            let ids = saved.compactMap { $0["id"] as? String }
            #expect(Array(ids.prefix(priorReceipts.count)) == priorReceipts)
            priorReceipts = ids
        }
        #expect(runner.targetCalls == Array(repeating: Invocation(arguments: Self.targetArgs, stdin: nil, timeout: 5), count: 2))
        let issued = persisted.withLock { $0 }
        #expect(issued.count == 2 && Set(issued).count == 2)
        for (call, candidate) in zip(runner.calls, issued) {
            let expected = Self.scopedArgs + ["access", "copy", Self.path, "--field", "password",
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
        let (_, saved) = try Self.state(file)
        #expect(saved.count == 1 && saved.first?["copyID"] as? String == Self.copyID)
        #expect(saved.first?["recoveryToken"] == nil)
        #expect(model.visibleValue == nil)
        #expect(runner.calls.count == 1) // owns a detached clearer; no client timer/re-query
        let relaunch = VaultCopyRecovery(file: file, ownerIsGone: { _ in true })
        #expect(!relaunch.hasUnconfirmedCopy)
        await relaunch.recoverOnLaunch(using: client)
        await relaunch.recoverOnLaunch(using: client)
        #expect(try Self.state(file).1.isEmpty)
        #expect(runner.calls.map(\.arguments) == [
            Self.scopedArgs + ["access", "copy", Self.path, "--field", "password", "--expect-version", Self.version, "--ttl", "30s", "--timeout", "60s", "--json"],
            Self.scopedArgs + ["access", "clipboard-clear", "--copy-id", Self.copyID, "--json"]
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
            let (_, rows) = try Self.state(file)
            let marker = try #require(rows.first)
            #expect(marker["inFlightAt"] as? Double == copiedAt.timeIntervalSinceReferenceDate)
            #expect(marker["recoveryToken"] == nil && rows.count == 1)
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
        let before = try Data(contentsOf: file)
        let relaunched = VaultCopyRecovery(file: file, ownerIsGone: { _ in true })
        #expect(relaunched.hasUnconfirmedCopy)
        await relaunched.recoverOnLaunch(using: client)
        await relaunched.recoverOnLaunch(using: client)
        #expect(runner.calls.count == 1) // no unsafe newest-record clear, even on repeated launch hooks
        #expect(relaunched.hasUnconfirmedCopy)
        #expect(try Data(contentsOf: file) == before)
        request.cancel()
        await request.value
        #expect(model.copyReceipt == nil)
    }

    @MainActor @Test(arguments: [false, true])
    func liveOwnerKeepsBlockedReceiptAndImmediatelyClears(advertised: Bool) async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let first = VaultCopyRecovery(file: file, wallNow: { Date(timeIntervalSince1970: 1_800_000_000) })
        let pin = VaultValueReleaseTests.acceptingPin()
        let allowReceipt = Mutex(false)
        let runner = Runner([
            Self.result("""
            {"schema_version":1,"path":"\(Self.path)","field":"password","version":"\(Self.version)","ttl":30,"copy_id":"\(Self.copyID)","expires_at":1800000030,"clearer":false}
            """), RecoveryResult.cleared.reply(echoing: "")
        ]) {
            let deadline = ContinuousClock.now + .seconds(10)
            while !allowReceipt.withLock({ $0 }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(allowReceipt.withLock { $0 })
        }
        let client = VaultValueClient(pin: pin, runner: runner)
        let statusRunner = Runner([Self.status(advertised ? Self.features : nil)])
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()),
                                     handshake: VaultAccessHandshake(pin: pin, runner: statusRunner), recovery: first)
        let request = Task { await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version) }
        defer { request.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while runner.calls.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(runner.calls.count == 1)
        let before = try Data(contentsOf: file)
        let row = try #require(try Self.state(file).1.first)
        #expect(row["copyID"] == nil)
        #expect(row["owner"] != nil)
        let unexpected = Runner([])
        let second = VaultCopyRecovery(file: file)
        await second.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: unexpected),
                                     handshake: VaultAccessHandshake(pin: pin, runner: unexpected))
        #expect(unexpected.calls.isEmpty)
        #expect(try Data(contentsOf: file) == before)
        #expect(second.hasUnconfirmedCopy == !advertised)

        allowReceipt.withLock { $0 = true }
        await request.value // Immediate recovery must run before the request returns, not at expiry.
        let selector = advertised ? ["--recovery-token", try #require(row["recoveryToken"] as? String)] : ["--copy-id", Self.copyID]
        #expect(runner.calls.last?.arguments == Self.scopedArgs + ["access", "clipboard-clear"] + selector + ["--json"])
        #expect(runner.calls.count == 2)
        #expect(model.copyReceipt?.clearerStarted == false)
        #expect(try Self.state(file).1.isEmpty)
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
        case invalidToken, conflictingFlags, unknownSchema, truncated, noFeature, targetMissing, clockJump

        func reply(echoing token: String) -> Reply {
            switch self {
            case .cleared, .foreign:
                let code = self == .foreign ? ",\"code\":\"clipboard_not_ours\"" : ""
                return VaultDesktopAccessTests.result("""
                {"schema_version":1,"copy_id":"\(VaultDesktopAccessTests.copyID)","cleared":\(self == .cleared),"ignored":"\(token)"\(code)}
                """, exit: self == .cleared ? 0 : 1)
            case .youngMiss, .secondMiss, .lateMiss, .clockJump:
                return Self.error("copy_not_found", 2, token)
            case .targetMissing:
                return Self.error("not_initialized", 3, token)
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
        let first = VaultCopyRecovery(file: file, wallNow: { copyTime }, uptimeNow: { 1000 })
        let candidate = try #require(try first.beginCopy(supportsRecoveryToken: true, target: Self.originalTarget).token)
        first.finishCopy()
        let pin = VaultValueReleaseTests.acceptingPin()
        let sequences: [RecoveryResult] = switch outcome {
        case .youngMiss, .clockJump: [.youngMiss, .cleared]
        case .secondMiss: [.youngMiss, .youngMiss, .cleared]
        case .pasteboardUnavailable, .writeFailed, .invalidToken, .conflictingFlags, .unknownSchema, .truncated, .noFeature, .targetMissing:
            [outcome, .cleared]
        default: [outcome]
        }
        for (index, answer) in sequences.enumerated() {
            let elapsed: Double = outcome == .lateMiss ? 100 : 2 + Double(index)
            let after = copyTime.addingTimeInterval(outcome == .clockJump ? 3600 : elapsed)
            let statusRunner = Runner([Self.status(answer == .noFeature ? nil : Self.features, gate: "off")])
            let handshake = VaultAccessHandshake(pin: pin, runner: statusRunner)
            let runner = Runner(answer == .noFeature ? [] : [answer.reply(echoing: candidate)])
            let client = VaultValueClient(pin: pin, runner: runner)
            let relaunched = VaultCopyRecovery(file: file, wallNow: { after }, uptimeNow: { 1000 + elapsed }, ownerIsGone: { _ in true })
            #expect(!relaunched.hasUnconfirmedCopy) // No warning while recovery is pending.
            await relaunched.recoverOnLaunch(using: client, handshake: handshake)
            await relaunched.recoverOnLaunch(using: client, handshake: handshake)
            #expect(statusRunner.calls.map(\.arguments) == [Self.scopedArgs + ["access", "status", "--json"]])
            let exact = runner.calls == (answer == .noFeature ? [] : [Invocation(
                arguments: Self.scopedArgs + ["access", "clipboard-clear", "--recovery-token", candidate, "--json"],
                stdin: nil, timeout: 70
            )])
            #expect(exact, "Expected one exact token clear or no clear on feature absence")
            let (_, saved) = try Self.state(file)
            switch answer {
            case .cleared, .foreign, .lateMiss:
                #expect(saved.isEmpty)
                #expect(!relaunched.hasUnconfirmedCopy)
            case .youngMiss:
                let retained = saved.first?["recoveryToken"] as? String == candidate
                #expect(retained && saved.count == 1)
                #expect(!relaunched.hasUnconfirmedCopy)
            default:
                let retained = saved.first?["recoveryToken"] as? String == candidate
                #expect(retained && saved.count == 1)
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

    @MainActor @Test(arguments: [false, true])
    func newerDeniedCopyPreservesOlderUnsettledAttempt(secondAdvertises: Bool) async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let pin = VaultValueReleaseTests.acceptingPin()
        let status = { VaultAccessHandshake(pin: pin, runner: Runner([Self.status(Self.features)])) }
        let copiedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let first = VaultCopyRecovery(file: file, wallNow: { copiedAt }, uptimeNow: { 1000 })
        // Vault may have published just before this simulated transport timeout.
        let firstClient = VaultValueClient(pin: pin, runner: Runner([.failure(.timeout)]))
        let aModel = await Self.model(client: firstClient, metadata: Metadata(Self.detail()), handshake: status(), recovery: first)
        await aModel.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        let a = try #require(try Self.state(file).1.first?["recoveryToken"] as? String)
        #expect(aModel.copyReceipt == nil)

        let second = VaultCopyRecovery(file: file, wallNow: { copiedAt.addingTimeInterval(1) }, uptimeNow: { 1001 }, ownerIsGone: { _ in true })
        let failedRecovery = Runner([RecoveryResult.pasteboardUnavailable.reply(echoing: a)])
        await second.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: failedRecovery), handshake: status())
        #expect(second.hasUnconfirmedCopy)
        let secondRunner = Runner([Self.refusal("approval_denied", exit: 3)])
        let secondHandshake = VaultAccessHandshake(pin: pin, runner: Runner([Self.status(secondAdvertises ? Self.features : nil)]))
        let bModel = await Self.model(client: VaultValueClient(pin: pin, runner: secondRunner), metadata: Metadata(Self.detail()),
                                      handshake: secondHandshake, recovery: second)
        await bModel.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        let (_, two) = try Self.state(file)
        try #require(two.count == 2)
        let priorKept = two.first?["recoveryToken"] as? String == a
        #expect(priorKept)
        let b = two.last?["recoveryToken"] as? String
        #expect((b != nil) == secondAdvertises)
        #expect(secondRunner.calls.count == 1 && bModel.copyReceipt == nil)

        let third = VaultCopyRecovery(file: file, wallNow: { copiedAt.addingTimeInterval(2) }, uptimeNow: { 1002 }, ownerIsGone: { _ in true })
        let recovery = Runner([RecoveryResult.cleared.reply(echoing: a)] + (b.map { [RecoveryResult.youngMiss.reply(echoing: $0)] } ?? []))
        await third.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: recovery), handshake: status())
        let tokens = [a] + (b.map { [$0] } ?? [])
        let exact = recovery.calls.map(\.arguments) == tokens.map {
            Self.scopedArgs + ["access", "clipboard-clear", "--recovery-token", $0, "--json"]
        }
        #expect(exact, "Newer denial must not overwrite the earlier exact selector")
        let (state, remaining) = try Self.state(file)
        #expect(remaining.count == 1)
        let correctSurvivor = remaining.first?["recoveryToken"] as? String == b
        #expect(correctSurvivor)
        #expect(state["legacyWarning"] as? Bool == false)
        #expect(third.hasUnconfirmedCopy == !secondAdvertises)
    }

    @MainActor @Test func staleStoreAppendsAndRecordsWithoutDroppingAnotherAttempt() throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let first = VaultCopyRecovery(file: file)
        let second = VaultCopyRecovery(file: file)
        let a = try first.beginCopy(supportsRecoveryToken: true, target: Self.originalTarget)
        let b = try second.beginCopy(supportsRecoveryToken: true, target: Self.originalTarget)
        let tokens = try Self.state(file).1.compactMap { $0["recoveryToken"] as? String }
        let keptBoth = tokens == [a.token, b.token].compactMap { $0 }
        #expect(keptBoth, "Starting a copy from a stale store must keep both attempts")

        let receipt = VaultCopyReceipt(copyID: Self.copyID, expiresAt: Date(), clearerStarted: true)
        let unused = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: Runner([]))
        first.record(receipt, attemptID: a.id, using: unused)
        let rows = try Self.state(file).1
        #expect(rows.count == 2 && rows.first?["copyID"] as? String == Self.copyID)
        let keptB = rows.last?["recoveryToken"] as? String == b.token
        #expect(keptB, "Writing a receipt from a stale store must keep the newer attempt")
    }

    @MainActor @Test func settlementAfterAnotherStoreAddsKeepsTheNewAttempt() async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let first = VaultCopyRecovery(file: file)
        let a = try #require(first.beginCopy(supportsRecoveryToken: true, target: Self.originalTarget).token)
        let recovering = VaultCopyRecovery(file: file, ownerIsGone: { _ in true })
        let adding = VaultCopyRecovery(file: file)
        let b = Mutex<String?>(nil)
        let runner = Runner([RecoveryResult.cleared.reply(echoing: a)]) {
            let token = try await adding.beginCopy(supportsRecoveryToken: true, target: Self.originalTarget).token
            b.withLock { $0 = token }
        }
        let pin = VaultValueReleaseTests.acceptingPin()
        await recovering.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: runner),
                                          handshake: VaultAccessHandshake(pin: pin, runner: Runner([Self.status(Self.features)])))
        let rows = try Self.state(file).1
        let newToken = try #require(b.withLock { $0 })
        let keptB = rows.count == 1 && rows.first?["recoveryToken"] as? String == newToken
        #expect(keptB, "A settlement must delete only the queried attempt even if another process has appended")
    }

    @MainActor @Test func fullCopyQueueKeepsEveryOlderHandle() throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let recovery = VaultCopyRecovery(file: file)
        let stale = VaultCopyRecovery(file: file)
        for _ in 0..<8 {
            _ = try recovery.beginCopy(supportsRecoveryToken: true, target: Self.originalTarget)
            recovery.finishCopy()
        }
        #expect(try Self.state(file).1.count == 8)
        let before = try Data(contentsOf: file)
        do {
            _ = try stale.beginCopy(supportsRecoveryToken: true, target: Self.originalTarget)
            Issue.record("A full recovery store must refuse rather than evict")
        } catch {
            #expect((error as? VaultValueError)?.code == "copy_recovery_queue_full")
        }
        let preserved = try Data(contentsOf: file) == before
        #expect(preserved)
    }

    @MainActor @Test(arguments: [false, true], [false, true])
    func changedSelectionStillRecoversOriginalVault(namedProfile: Bool, hasReceipt: Bool) async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let pin = VaultValueReleaseTests.acceptingPin()
        let secondVault = "/pinned-fixture/vault B"
        let profile = namedProfile ? "team" : nil
        let scope = Self.scopedArgs + (profile.map { ["--profile", $0] } ?? [])

        let receipt = Self.result("""
        {"schema_version":1,"path":"\(Self.path)","field":"password","version":"\(Self.version)","ttl":30,"copy_id":"\(Self.copyID)","expires_at":1800000030,"clearer":true}
        """)
        let runner = Runner([receipt])
        let client = VaultValueClient(pin: pin, runner: runner)
        let target = try await client.resolveClipboardTarget(profile: profile)
        #expect(target == VaultClipboardTarget(vaultPath: Self.originalVault, profile: profile))
        if namedProfile {
            #expect(runner.targetCalls.map(\.arguments) == [["--color", "never", "--profile", "team", "auth", "status", "--json"]])
        } else {
            #expect(runner.targetCalls.map(\.arguments) == [Self.targetArgs])
        }
        #expect(runner.calls.isEmpty)
        let first = VaultCopyRecovery(file: file)
        let attempt = try first.beginCopy(supportsRecoveryToken: true, target: target)
        let token = try #require(attempt.token)
        let copied = try await client.copy(path: Self.path, field: "password", version: Self.version, target: target, recoveryToken: token)
        let exactCopy = runner.calls.last?.arguments == scope + ["access", "copy", Self.path, "--field", "password",
            "--expect-version", Self.version, "--ttl", "30s", "--timeout", "60s", "--recovery-token", token, "--json"]
        #expect(exactCopy)
        if hasReceipt { first.record(copied, attemptID: attempt.id, using: client) }
        first.finishCopy()
        let saved = try #require(try Self.state(file).1.first?["target"] as? [String: String])
        #expect(saved["vaultPath"] == Self.originalVault && saved["profile"] == profile)

        let recoveryRunner = Runner([.commandResult { args in
            // A new default/repointed profile resolves to B if any call omits
            // the explicit path. Only the original vault has the fixture item.
            guard args.contains(Self.originalVault) else {
                return RecoveryResult.errorResult("copy_not_found", 2, token)
            }
            return CLIResult(stdout: Data("{\"schema_version\":1,\"copy_id\":\"\(Self.copyID)\",\"cleared\":true}".utf8),
                             stderr: Data(), exitCode: 0, isTruncated: false)
        }], targetReply: Self.targetResult(secondVault))
        let statusRunner = Runner(hasReceipt ? [] : [Self.status(Self.features, gate: "off")], targetReply: Self.targetResult(secondVault))
        let relaunched = VaultCopyRecovery(file: file, ownerIsGone: { _ in true })
        await relaunched.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: recoveryRunner),
                                         handshake: VaultAccessHandshake(pin: pin, runner: statusRunner))
        let selector = hasReceipt ? ["--copy-id", Self.copyID] : ["--recovery-token", token]
        let exact = recoveryRunner.calls.map(\.arguments) == [scope + ["access", "clipboard-clear"] + selector + ["--json"]]
        #expect(exact, "Recovery did not pin the original vault and profile")
        #expect(statusRunner.calls.map(\.arguments) == (hasReceipt ? [] : [scope + ["access", "status", "--json"]]))
        #expect(recoveryRunner.targetCalls.isEmpty && statusRunner.targetCalls.isEmpty)
        #expect(try Self.state(file).1.isEmpty)
        #expect(!relaunched.hasUnconfirmedCopy)
    }

    @MainActor @Test(arguments: [false, true], [false, true])
    func repointedSymlinkKeepsOriginalHandleAfterScopedUnlock(presence: Bool, hasReceipt: Bool) async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appendingPathComponent("physical-vault")
        let other = directory.appendingPathComponent("different-vault")
        let alias = directory.appendingPathComponent("vault-alias")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let aliasPath = alias.path
        let profile = "team"
        let scope = ["--color", "never", "--vault", aliasPath, "--profile", profile]
        let unlockArgs = scope + ["unlock", "--ttl", "15m", "--no-pipe-warning"]
        let pin = VaultValueReleaseTests.acceptingPin()
        let receipt = Self.result("""
        {"schema_version":1,"path":"\(Self.path)","field":"password","version":"\(Self.version)","ttl":30,"copy_id":"\(Self.copyID)","expires_at":1800000030,"clearer":true}
        """)
        let typedCalls = Mutex<[Invocation]>([])
        let metadata = Metadata(Self.detail())
        metadata.scopedUnlock = VaultClient(pin: pin) { _, args, stdin, timeout in
            typedCalls.withLock { $0.append(Invocation(arguments: args, stdin: stdin, timeout: timeout)) }
            return stdin == nil ? Self.targetResult(aliasPath).stdout : Data()
        }
        let runner = Runner((presence ? [Self.result("")] : []) + [hasReceipt ? receipt : .failure(.timeout)],
                            targetReply: Self.targetResult(aliasPath))
        let client = VaultValueClient(pin: pin, runner: runner)
        let file = directory.appendingPathComponent("copy-state.json")
        let dispatch = Date(timeIntervalSince1970: 1_800_000_000)
        let first = VaultCopyRecovery(file: file, wallNow: { dispatch }, uptimeNow: { 1000 })
        let enabled = Handshake(presence: presence, supportsRecoveryToken: true)
        let model = await Self.model(client: client, metadata: metadata, handshake: enabled, recovery: first)
        model.passphrase = presence ? "" : Self.canary
        await model.unlock(profile: profile)
        #expect(model.errorMessage == nil)
        let authArgs = ["--color", "never", "--profile", profile, "auth", "status", "--json"]
        if presence {
            #expect(runner.calls == [Invocation(arguments: unlockArgs, stdin: nil, timeout: 70)])
            #expect(runner.targetCalls.map(\.arguments) == [authArgs])
            #expect(typedCalls.withLock { $0.isEmpty })
        } else {
            #expect(runner.calls.isEmpty)
            #expect(typedCalls.withLock { $0 } == [
                Invocation(arguments: authArgs, stdin: nil, timeout: 5),
                Invocation(arguments: unlockArgs, stdin: Data((Self.canary + "\n").utf8), timeout: 60)
            ])
        }

        // A remapped selection must not silently switch the session between unlock and copy.
        runner.targetReply.withLock { $0 = Self.targetResult(other.path) }
        await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        #expect(model.errorMessage == "The selected vault changed. Unlock it again before copying.")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(runner.calls.count == (presence ? 1 : 0))

        runner.targetReply.withLock { $0 = Self.targetResult(aliasPath) }
        await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        let copyArgs = try #require(runner.calls.last?.arguments)
        #expect(Array(copyArgs.prefix(scope.count)) == scope)
        let tokenIndex = try #require(copyArgs.firstIndex(of: "--recovery-token"))
        let token = copyArgs[tokenIndex + 1]
        let row = try #require(try Self.state(file).1.first)
        let savedTarget = row["target"] as? [String: String]
        #expect(savedTarget?["vaultPath"] == aliasPath && savedTarget?["profile"] == profile)
        #expect(row["ledgerPath"] as? String == VaultCopyRecovery.realPath(real.path))
        #expect((row["copyID"] as? String) == (hasReceipt ? Self.copyID : nil))
        #expect((row["recoveryToken"] as? String) == (hasReceipt ? nil : token))

        let before = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
        let unexpected = Runner([])
        let mismatch = VaultCopyRecovery(file: file, wallNow: { dispatch.addingTimeInterval(120) },
                                         uptimeNow: { 1120 }, ownerIsGone: { _ in true })
        await mismatch.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: unexpected),
                                       handshake: VaultAccessHandshake(pin: pin, runner: unexpected))
        #expect(unexpected.calls.isEmpty && unexpected.targetCalls.isEmpty)
        #expect(mismatch.hasUnconfirmedCopy)
        #expect(try Data(contentsOf: file) == before)

        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let recoveryRunner = Runner([RecoveryResult.cleared.reply(echoing: token)])
        let relaunched = VaultCopyRecovery(file: file, ownerIsGone: { _ in true })
        let handshake = VaultAccessHandshake(pin: pin, runner: Runner(hasReceipt ? [] : [Self.status(Self.features)]))
        await relaunched.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: recoveryRunner), handshake: handshake)
        let selector = hasReceipt ? ["--copy-id", Self.copyID] : ["--recovery-token", token]
        #expect(recoveryRunner.calls.map(\.arguments) == [scope + ["access", "clipboard-clear"] + selector + ["--json"]])
        #expect(try Self.state(file).1.isEmpty)
    }

    @MainActor @Test func malformedTargetRefusesBeforeAnyCopyOrMarker() async {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy-state.json")
        let pin = VaultValueReleaseTests.acceptingPin()
        let runner = Runner([], targetReply: Self.targetResult("relative/untrusted"))
        let model = await Self.model(client: VaultValueClient(pin: pin, runner: runner), metadata: Metadata(Self.detail()),
                                     recovery: VaultCopyRecovery(file: file))
        await model.requestValue(.copy, path: Self.path, field: "password", version: Self.version)
        #expect(runner.targetCalls.count == 1 && runner.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(model.errorMessage == "Copy did not start because Symaira Vault could not identify the selected vault.")
    }

    @MainActor @Test func unboundLegacyAttemptNeverTargetsNewDefault() async throws {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("copy-state.json")
        try Data("{\"copyID\":\"\(Self.copyID)\",\"inFlightAt\":0}".utf8).write(to: file)
        let runner = Runner([])
        let pin = VaultValueReleaseTests.acceptingPin()
        let launch = VaultCopyRecovery(file: file)
        await launch.recoverOnLaunch(using: VaultValueClient(pin: pin, runner: runner),
                                     handshake: VaultAccessHandshake(pin: pin, runner: runner))
        #expect(launch.hasUnconfirmedCopy)
        #expect(runner.calls.isEmpty && runner.targetCalls.isEmpty)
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
                                               target: Self.originalTarget, recoveryToken: candidate)
                Issue.record("Expected a code-only copy failure")
            } catch {
                let leaked = String(reflecting: error).contains(candidate)
                #expect(!leaked)
                #expect((error as? VaultValueError)?.code == code)
            }
        }
        let clearClient = VaultValueClient(pin: pin, runner: Runner([RecoveryResult.error(candidate, 9, candidate)]))
        do {
            _ = try await clearClient.clipboardClear(recoveryToken: candidate, target: Self.originalTarget)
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

    @MainActor @Test func wallRollbackCannotExtendDisclosure() async {
        let clock = Clock()
        let runner = Runner([Self.reveal("password")])
        let client = VaultValueClient(pin: VaultValueReleaseTests.acceptingPin(), runner: runner)
        let model = await Self.model(client: client, metadata: Metadata(Self.detail()), clock: clock)
        await model.requestValue(.reveal, path: Self.path, field: "password", version: Self.version)

        clock.elapsed += .seconds(29)
        clock.wall.addTimeInterval(-3600)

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
            let scopedUnlock = Self.scopedArgs + args.dropFirst(2)
            #expect(runner.calls == [Invocation(arguments: scopedUnlock, stdin: nil, timeout: 70)])
            #expect(runner.targetCalls == [Invocation(arguments: Self.targetArgs, stdin: nil, timeout: 5)])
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
