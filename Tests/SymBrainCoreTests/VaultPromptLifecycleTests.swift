import AppKit
import Darwin
import Foundation
import Security
import Synchronization
import Testing
@testable import SymBrainCore

@Suite(.serialized, .enabled(if: {
    if #available(macOS 27, *) { return true }
    return false
}(), "Atomic close-on-exec pipes require macOS 27"))
struct VaultPromptLifecycleTests {
    enum Phase: Sendable { case suspended, resumed }
    enum Consumer: Sendable { case symDesk }

    struct Accept: VaultRunningCodeValidating {
        func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool { true }
    }

    final class ChildProbe: VaultRunningCodeValidating {
        let phase: Phase
        let lifetime = VaultPromptLifetime()
        let validationGate = DispatchSemaphore(value: 0)
        private let events = Mutex<[VaultSuspendedLaunch.Event]>([])
        init(_ phase: Phase) { self.phase = phase }

        func validateRunningChild(pid: Int32, expected: VaultCodeIdentity) -> Bool {
            phase == .resumed || validationGate.wait(timeout: .now() + 8) == .success
        }

        func run(marker: URL) async throws {
            let runner = VaultBoundValueRunner(validator: self, lifetime: lifetime) { [self] event in
                events.withLock { $0.append(event) }
            }
            // No external descendant: exec replaces the same PID, with the
            // ignored SIGTERM disposition preserved into /bin/sleep.
            _ = try await runner.run(binary: Self.binary("/bin/sh"), arguments: [
                "-c", "trap '' TERM; printf ready > \"$1\"; exec /bin/sleep 20", "sh", marker.path
            ], timeout: 12)
        }

        static func binary(_ path: String, hash: String = "fixture") -> VaultPinnedBinary {
            VaultPinnedBinary(path: path, requestedPath: path,
                              identity: VaultCodeIdentity(path: path, cdhash: hash, teamIdentifier: nil, identifier: "fixture"))
        }

        var pid: pid_t? {
            events.withLock { events in
                events.compactMap { event in
                    if case .spawned(let pid) = event { return pid }
                    return nil
                }.first
            }
        }

        func signals(for pid: pid_t) -> [Int32] {
            events.withLock { events in
                events.compactMap { event in
                    if case .signalled(let found, let signal) = event, found == pid { return signal }
                    return nil
                }
            }
        }

        func reaped(_ pid: pid_t) -> Bool {
            events.withLock { $0.contains { if case .reaped(pid, _) = $0 { return true }; return false } }
        }
    }

    @MainActor final class Interleaving: VaultValueOperating {
        let second: ChildProbe
        let marker: URL
        private(set) var calls = 0
        private var first: CheckedContinuation<Void, Never>?
        var firstIsWaiting: Bool { first != nil }
        init(second: ChildProbe, marker: URL) { self.second = second; self.marker = marker }
        func releaseFirst() { first?.resume(); first = nil }

        func reveal(path: String, field: String, version: String, profile: String?) async throws -> VaultReleasedValue {
            calls += 1
            if calls == 1 {
                // Deliberately ignore cancellation until the second owns its
                // child. The first task's defer then runs before Cancel #2.
                await withCheckedContinuation { first = $0 }
            } else {
                do { try await second.run(marker: marker) }
                catch is CancellationError { /* Simulate a late successful client answer after reaping. */ }
            }
            return VaultReleasedValue(operation: .reveal, path: path, field: field, version: version,
                                      text: VaultDesktopAccessTests.canary)
        }

        func totp(path: String, version: String, profile: String?) async throws -> VaultReleasedValue {
            Issue.record("Disabled TOTP trigger launched during approval")
            throw VaultValueError.invalidResponse
        }
    }

    @MainActor @Test(arguments: [Phase.suspended, .resumed])
    func oldDeferCannotOrphanReplacementAndCancelReapsIt(_ phase: Phase) async throws {
        let directory = try Self.fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("ran")
        let probe = ChildProbe(phase)
        defer { probe.validationGate.signal() }
        let client = Interleaving(second: probe, marker: marker)
        let detail = VaultDesktopAccessTests.detail()
        let model = VaultViewModel(client: VaultDesktopAccessTests.Metadata(detail),
                                   handshake: VaultDesktopAccessTests.Handshake(), valueClient: client,
                                   valueLogger: VaultDesktopAccessTests.Logger())
        model.availability = .ready
        await model.refreshValueAccess()
        await model.select(path: detail.path)

        let older = Task { await model.requestValue(.reveal, path: detail.path, field: "password", version: detail.version) }
        defer { older.cancel(); client.releaseFirst() }
        try await Self.waitFor { client.firstIsWaiting }
        #expect(model.isAwaitingValue)
        model.cancelValueRequest()
        let newer = Task { await model.requestValue(.reveal, path: detail.path, field: "url", version: detail.version) }
        defer { newer.cancel() }
        try await Self.waitFor { probe.pid != nil && (phase == .suspended || FileManager.default.fileExists(atPath: marker.path)) }
        let pid = try #require(probe.pid)
        client.releaseFirst()
        await older.value

        #expect(model.isAwaitingValue)
        #expect(model.visibleValue == nil)
        for operation in [VaultValueOperation.reveal, .totp, .copy] {
            #expect(model.valueControlReason(operation) == "An approval is already pending.")
        }
        model.requestReveal(path: detail.path, field: "password")
        model.requestTotp(path: detail.path)
        model.requestCopy(path: detail.path, field: "password")
        #expect(client.calls == 2)
        model.cancelValueRequest()
        try await Self.waitFor { probe.reaped(pid) }
        await newer.value
        Self.expectReaped(pid, probe: probe, phase: phase)
        #expect(!model.isAwaitingValue)
        #expect(model.visibleValue == nil)
        #expect(model.copyReceipt == nil)
        #expect(FileManager.default.fileExists(atPath: marker.path) == (phase == .resumed))
    }

    @MainActor @Test(arguments: [Consumer.symDesk], [Phase.suspended, .resumed])
    func bothAppConsumersUseSynchronousWillTerminateReaping(_ consumer: Consumer, phase: Phase) async throws {
        // Desktop is now the only consuming app. Verify its entry point and
        // exercise the observer with an isolated center so the test never
        // posts a quit to the test host or a real app.
        let file = "Sources/SymDeskApp/SymDeskApp.swift"
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        #expect(try String(contentsOf: repo.appendingPathComponent(file), encoding: .utf8)
            .contains("VaultPromptLifetime.installApplicationTerminationObserver()"))
        let center = NotificationCenter()
        let probe = ChildProbe(phase)
        defer { probe.validationGate.signal() }
        let token = probe.lifetime.observeTermination(in: center)
        defer { center.removeObserver(token) }
        let directory = try Self.fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("ran")
        // A separate synthetic process represents Vault's detached clearer:
        // it is intentionally not registered in the app's command lifetime.
        let clearer = Process()
        clearer.executableURL = URL(fileURLWithPath: "/bin/sleep")
        clearer.arguments = ["20"]
        try clearer.run()
        defer {
            if clearer.isRunning { _ = kill(clearer.processIdentifier, SIGTERM) }
            clearer.waitUntilExit()
        }
        let task = Task { try await probe.run(marker: marker) }
        defer { task.cancel() }
        try await Self.waitFor { probe.pid != nil && (phase == .suspended || FileManager.default.fileExists(atPath: marker.path)) }
        let pid = try #require(probe.pid)
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        Self.expectReaped(pid, probe: probe, phase: phase)
        #expect(clearer.isRunning)
        probe.validationGate.signal()
        if case .success = await task.result { Issue.record("Quit yielded a successful Vault result") }
        let afterQuit = probe.lifetime.spawn(observe: { _ in }) {
            Issue.record("Quit did not fence another spawn")
            return (1, 0)
        }
        #expect(afterQuit.0 == ECANCELED)
    }

    @Test func pinnedDynamicGuestAcceptsAdHocFixtureAndRejectsPostExecSwap() async throws {
        let directory = try Self.fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launchPath = directory.appendingPathComponent("launch")
        let approvedPath = directory.appendingPathComponent("approved")
        let retainedPath = directory.appendingPathComponent("retained")
        let source = directory.appendingPathComponent("fixture.c")
        try Data("int main(void) { return 0; }\n".utf8).write(to: source)
        for (path, id) in [(launchPath, "fixture.running"), (approvedPath, "fixture.approved")] {
            // Fresh native Mach-O avoids copying a platform binary or probing
            // the wrong slice of a universal binary. Ad-hoc signing uses no identity.
            try Self.runTool("/usr/bin/xcrun", ["clang", source.path, "-o", path.path])
            try Self.runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", id, path.path])
        }
        let runningHash = try Self.staticHash(launchPath)
        let approvedHash = try Self.staticHash(approvedPath)
        try #require(runningHash != approvedHash)
        let validator = VaultLoadedCodeValidator(team: "fixture", identifier: "fixture") { hash in
            var requirement: SecRequirement?
            let status = SecRequirementCreateWithString("cdhash H\"\(hash)\"" as CFString, [], &requirement)
            return status == errSecSuccess ? requirement : nil
        }
        let outcomes = Mutex<[Bool]>([])
        _ = try await VaultSuspendedLaunch.run(path: launchPath.path, arguments: [], timeout: 5, maxOutputBytes: 4096) { pid in
            func accepts(_ path: String, _ hash: String) -> Bool {
                validator.validateRunningChild(pid: pid, expected: Self.ChildProbe.binary(path, hash: hash).identity!)
            }
            do {
                let positive = accepts(launchPath.path, runningHash)
                let wrongHashSamePath = accepts(launchPath.path, approvedHash)
                try FileManager.default.linkItem(at: launchPath, to: retainedPath)
                guard Darwin.rename(approvedPath.path, launchPath.path) == 0 else { return false }
                let onDiskNowApproved = try Self.staticHash(launchPath) == approvedHash
                // Pass the kernel's actual running path with both hashes as a
                // control: rejection must not rely on the path check alone.
                var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
                let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
                let runningPath = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
                let stillRunning = length > 0 && accepts(runningPath, runningHash)
                let swappedHashAtRunningPath = length > 0 && accepts(runningPath, approvedHash)
                let swappedApproval = accepts(launchPath.path, approvedHash)
                outcomes.withLock { $0 = [positive, wrongHashSamePath, onDiskNowApproved, stillRunning, swappedHashAtRunningPath, swappedApproval] }
                return true // The always-inert fixture may exit; assert the actual validator decisions below.
            } catch {
                return false
            }
        }
        #expect(outcomes.withLock { $0 } == [true, false, true, true, false, false])
    }

    @MainActor @Test(arguments: [Consumer.symDesk], [false, true])
    func legacyTypedUnlockReapsBeforeQuitReturnsAndFencesLateSpawn(_ consumer: Consumer, ignoresTerm: Bool) async throws {
        let file = "Sources/SymDeskApp/SymDeskApp.swift"
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        #expect(try String(contentsOf: repo.appendingPathComponent(file), encoding: .utf8)
            .contains("VaultPromptLifetime.installApplicationTerminationObserver()"))

        let center = NotificationCenter()
        let lifetime = VaultPromptLifetime()
        let observer = lifetime.observeTermination(in: center)
        defer { center.removeObserver(observer) }
        let directory = try Self.fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = VaultDesktopAccessTests.canary
        let trap = ignoresTerm ? "trap '' TERM" : "trap 'exit 23' TERM"
        let binary = try scriptedVaultBinary("""
            #!/bin/sh
            [ "$#" -eq 6 ] && [ "$1 $2 $3 $4 $6" = '--color never unlock --ttl --no-pipe-warning' ] || exit 11
            IFS= read -r line && [ "$line" = '\(input)' ] || exit 12
            if [ "$5" = 5m ]; then exit 0; fi
            [ "$5" = 15m ] || exit 13
            \(trap)
            printf ready > "$0.ready"
            while :; do :; done
            """, in: directory)
        let pin = scriptedVaultPin(binary)
        let successful = VaultClient(pin: pin, useBoundUnlock: { false }, unlockLifetime: lifetime)
        try await successful.unlock(passphrase: input, ttl: "5m")

        let ready = binary.path + ".ready"
        let events = Mutex<[VaultSuspendedLaunch.Event]>([])
        let preparations = Mutex(0)
        let cleanEnvironment = Mutex(true)
        let allowLate = Mutex(false)
        defer { allowLate.withLock { $0 = true } }
        let client = VaultClient(pin: pin, useBoundUnlock: { false }, unlockLifetime: lifetime) { event in
            if case .environmentReady(let env) = event {
                cleanEnvironment.withLock { $0 = $0 && !env.contains { $0.contains(input) } }
                let isLate = preparations.withLock { $0 += 1; return $0 == 2 }
                if isLate {
                    let deadline = ContinuousClock.now + .seconds(8)
                    while !allowLate.withLock({ $0 }), ContinuousClock.now < deadline { usleep(2_000) }
                }
            } else {
                events.withLock { $0.append(event) }
            }
        }
        let active = Task { try await client.unlock(passphrase: input) }
        defer { active.cancel() }
        try await Self.waitFor { FileManager.default.fileExists(atPath: ready) }
        let pids = events.withLock { $0.compactMap { if case .spawned(let pid) = $0 { return pid }; return nil } }
        let pid = try #require(pids.first)
        #expect(pids.count == 1)
        // Hold the second attempt immediately before the registry's spawn fence.
        let late = Task { try await client.unlock(passphrase: input) }
        defer { late.cancel() }
        try await Self.waitFor { preparations.withLock { $0 } == 2 }
        let beforeQuit = ContinuousClock.now
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        if ignoresTerm { #expect(beforeQuit.duration(to: .now) >= .milliseconds(250)) }
        let outcome = events.withLock { $0 }
        #expect(outcome.compactMap { if case .signalled(pid, let signal) = $0 { return signal }; return nil }
                == (ignoresTerm ? [SIGCONT, SIGTERM, SIGKILL] : [SIGCONT, SIGTERM]))
        #expect(outcome.contains { if case .reaped(pid, let status) = $0 { return status == (ignoresTerm ? SIGKILL : 23 << 8) }; return false })
        var status: Int32 = 0
        let waited = waitpid(pid, &status, WNOHANG)
        let waitError = errno
        #expect(waited == -1 && waitError == ECHILD)
        allowLate.withLock { $0 = true }
        if case .success = await active.result { Issue.record("Quit yielded a successful unlock") }
        if case .success = await late.result { Issue.record("Late unlock succeeded after the quit fence") }
        #expect(events.withLock { $0.filter { if case .spawned = $0 { return true }; return false }.count } == 1)
        #expect(cleanEnvironment.withLock { $0 })
    }

    @Test func boundRunnerTransmitsCanaryOnlyOverItsAnonymousStdinPipe() async throws {
        let input = Data(VaultDesktopAccessTests.canary.utf8)
        let runner = VaultBoundValueRunner(validator: Accept(), observe: { _ in })
        let echo = try await runner.run(binary: ChildProbe.binary("/bin/cat"), arguments: [], stdin: input, timeout: 5)
        #expect(echo.stdout == input)
        #expect(echo.stderr.isEmpty && echo.exitCode == 0 && !echo.isTruncated)
    }

    private static func runTool(_ path: String, _ arguments: [String]) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: path)
        tool.arguments = arguments
        tool.standardOutput = FileHandle.nullDevice
        // xctest injects DYLD_* search paths for the test bundle. Where SIP does
        // not strip them (hosted CI images), they reach xcrun, which then loads a
        // mismatched DVTFoundation and exits 72. The fixture tools need none.
        let inherited = ProcessInfo.processInfo.environment
        let injected = inherited.keys.filter { $0.hasPrefix("DYLD_") || $0.hasPrefix("__XPC_DYLD_") }.sorted()
        tool.environment = inherited.filter { !injected.contains($0.key) }
        // Keep the tool's diagnostics: a failing fixture build on a CI image
        // is otherwise indistinguishable from a product failure.
        let errors = Pipe()
        tool.standardError = errors
        try tool.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        try #require(
            tool.terminationStatus == 0,
            "Local ad-hoc fixture tool failed: \(path) \(arguments.joined(separator: " ")) exit \(tool.terminationStatus) (removed: \(injected.joined(separator: ","))): \(String(decoding: diagnostics.prefix(4096), as: UTF8.self))"
        )
    }

    private static func staticHash(_ path: URL) throws -> String {
        var code: SecStaticCode?
        try #require(SecStaticCodeCreateWithPath(path as CFURL, [], &code) == errSecSuccess)
        let staticCode = try #require(code)
        var information: CFDictionary?
        try #require(SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess)
        let values = try #require(information as? [String: Any])
        let hash = try #require(values[kSecCodeInfoUnique as String] as? Data)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private static func fixtureDirectory() throws -> URL {
        let directory = symBrainTestTemporaryDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @MainActor private static func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(predicate())
    }

    private static func expectReaped(_ pid: pid_t, probe: ChildProbe, phase: Phase) {
        #expect(probe.reaped(pid))
        let expected = phase == .resumed ? [SIGCONT, SIGTERM, SIGKILL] : [SIGTERM, SIGKILL]
        #expect(probe.signals(for: pid) == expected)
        var status: Int32 = 0
        let waited = waitpid(pid, &status, WNOHANG)
        let waitError = errno
        #expect(waited == -1 && waitError == ECHILD)
    }
}
