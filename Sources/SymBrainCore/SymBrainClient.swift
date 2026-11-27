// SymBrainCore — typed client over the symbrain CLI.
//
// Uses SymairaCLIRunner for subprocess execution with timeouts and
// snake_case JSON decoding, and BinaryLocator for binary discovery.

#if os(macOS)
import Foundation
import SymairaCLIRunner
import SymairaToolKit

/// Locates and executes the `symbrain` CLI binary.
public struct SymBrainClient: Sendable {
    public let locator: BinaryLocator
    public let runner: CLIRunner
    /// Directories of the host bundle that `BinaryLocator` searches first:
    /// `Contents/Resources`, then the executable directory.
    private let bundleDirectories: [String]
    /// Environment entries merged over the child's inherited environment for
    /// every `symbrain` call this client makes. Empty in the apps; tests set
    /// an isolated `HOME`/`CFFIXED_USER_HOME` and XDG folders so that even a
    /// binary that does run can only reach throw-away folders.
    public let childEnvironment: [String: String]

    public init(
        userOverride: URL? = nil,
        searchPATH: String? = nil,
        extraDirectories: [String] = [
            "~/.symaira/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ],
        runner: CLIRunner = CLIRunner(),
        bundle: Bundle? = Bundle.main,
        home: String = NSHomeDirectory(),
        environment: [String: String] = [:]
    ) {
        self.runner = runner
        self.childEnvironment = environment
        self.bundleDirectories = [
            bundle?.resourceURL?.path,
            bundle?.executableURL?.deletingLastPathComponent().path,
        ].compactMap { $0 }
        self.locator = BinaryLocator(
            bundle: bundle,
            userOverride: userOverride,
            searchPATH: Self.absoluteSearchPATH(
                searchPATH ?? ProcessInfo.processInfo.environment["PATH"] ?? ""),
            extraDirectories: Self.absoluteDirectories(extraDirectories, home: home)
        )
    }

    // MARK: - Search directories

    /// `~` and `~/…` in a configured directory mean the user's home. The
    /// locator does not expand them, so `~/.symaira/bin` was probed as a
    /// directory named `~` under the current working directory.
    public static func expandingTilde(_ path: String, home: String = NSHomeDirectory()) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        return path
    }

    /// The directories that can be searched safely: `~` expanded, and only
    /// absolute ones. A relative directory would resolve against the current
    /// working directory of whatever started the app.
    public static func absoluteDirectories(_ directories: [String], home: String = NSHomeDirectory()) -> [String] {
        directories.map { expandingTilde($0, home: home) }.filter { $0.hasPrefix("/") }
    }

    /// A `PATH` value reduced to its absolute entries (empty and relative
    /// entries such as `.` or `bin` are dropped).
    public static func absoluteSearchPATH(_ path: String) -> String {
        path.split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0.hasPrefix("/") }
            .joined(separator: ":")
    }

    // MARK: - Binary resolution

    /// Resolve the brain CLI. An explicit user override always wins (it is a
    /// chosen path, not a discovery candidate). Otherwise `symaira` is
    /// preferred; the old `symbrain` binary stays a fallback for one release.
    public func resolveBinary() -> URL? {
        if let userOverride = locator.userOverride {
            // `locate` used to verify this; an explicit path is still a
            // candidate, not a promise that the file is executable now.
            return FileManager.default.isExecutableFile(atPath: userOverride.path)
                ? userOverride : nil
        }
        // Finder-launched apps have an empty PATH, so the Homebrew directories
        // are searched by the locator as well. Homebrew's prefix may be
        // group-writable, which is expected and why unverified hits are allowed.
        return locator.locate("symaira", allowUnverified: true)?.url
            ?? locator.locate("symbrain", allowUnverified: true)?.url
    }

    /// `true` when the preferred `symaira` binary was found. Former
    /// `symbrain` commands live one noun below its root.
    public var usesUnifiedCLI: Bool {
        resolveBinary()?.deletingPathExtension().lastPathComponent == "symaira"
    }

    /// Prepends `agents` only when the unified binary is in use. A legacy
    /// `symbrain` binary keeps its original argument vector.
    public func preferredArguments(_ arguments: [String]) -> [String] {
        usesUnifiedCLI ? ["agents"] + arguments : arguments
    }

    /// The name used in errors and About rows for the resolved binary.
    public var resolvedToolName: String { usesUnifiedCLI ? "symaira agents" : "symbrain" }

    /// A user-facing explanation of the complete automatic search.
    ///
    /// This deliberately does not suggest PATH as the primary remedy: a
    /// Finder-launched app commonly has no shell PATH at all.
    public var binarySearchDiagnostic: String {
        var lines = ["The “symaira” CLI binary was not found (nor its legacy “symbrain” fallback). Searched directories:"]
        if let userOverride = locator.userOverride {
            let status = FileManager.default.isExecutableFile(
                atPath: userOverride.path
            ) ? "found" : "not found"
            lines.append("- Binary Path Override (\(userOverride.path)): \(status)")
        }
        lines += bundleDirectories.map { directory in
            "- \(directory): \(binaryStatus(in: directory)) (app bundle)"
        }
        let pathDirectories = locator.searchPATH
            .split(separator: ":")
            .map(String.init)
        if pathDirectories.isEmpty {
            lines.append("- PATH (empty)")
        } else {
            lines += pathDirectories.map { directory in
                "- \(directory): \(binaryStatus(in: directory))"
            }
        }
        lines += locator.extraDirectories.map { directory in
            "- \(directory): \(binaryStatus(in: directory))"
        }
        lines.append("Install Symaira with Homebrew or set a Binary Path Override in Settings.")
        return lines.joined(separator: "\\n")
    }

    private func binaryStatus(in directory: String) -> String {
        for name in ["symaira", "symbrain"] {
            let path = URL(fileURLWithPath: directory).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: path) { return "found \(name)" }
        }
        return "not found"
    }

    // MARK: - init

    /// Run `symbrain init` to create the initial configuration.
    public func initialize() async throws -> String {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        let result = try await runner.run(binary, arguments: preferredArguments(["init"]), environment: childEnvironment)
        guard result.exitCode == 0 else {
            throw CLIRunnerError.executionFailed(code: result.exitCode, fullStderr: result.stderrText)
        }
        return result.stdoutText
    }

    // MARK: - version --json

    /// Run `symbrain version --json` and decode the result.
    public func version() async throws -> VersionInfo {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        return try await runner.runDecoding(
            VersionInfo.self,
            executable: binary,
            arguments: preferredArguments(["version", "--json"]),
            environment: childEnvironment
        )
    }

    // MARK: - doctor --json

    /// Run `symbrain doctor --json` and decode the result.
    public func doctor() async throws -> BrainDoctorReport {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        return try await runner.runDecoding(
            BrainDoctorReport.self,
            executable: binary,
            arguments: preferredArguments(["doctor", "--json"]),
            environment: childEnvironment
        )
    }

    // MARK: - profile list --json

    /// Run `symbrain profile list --json` and decode the result.
    public func profileList() async throws -> [ProfileSummary] {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        return try await runner.runDecoding(
            [ProfileSummary].self,
            executable: binary,
            arguments: preferredArguments(["profile", "list", "--json"]),
            environment: childEnvironment
        )
    }

    // MARK: - profile show <name> --json

    /// Run `symbrain profile show <name> --json` and decode the result.
    public func profileShow(name: String) async throws -> ProfileDetail {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        return try await runner.runDecoding(
            ProfileDetail.self,
            executable: binary,
            arguments: preferredArguments(["profile", "show", name, "--json"]),
            environment: childEnvironment
        )
    }

    // MARK: - profile add / remove (text output)

    /// Run `symbrain profile add <name> [--from <template>]`.
    public func profileAdd(name: String, from template: String? = nil) async throws -> String {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        var args = ["profile", "add", name]
        if let template {
            args += ["--from", template]
        }
        let result = try await runner.run(binary, arguments: preferredArguments(args), environment: childEnvironment)
        guard result.exitCode == 0 else {
            throw CLIRunnerError.executionFailed(code: result.exitCode, fullStderr: result.stderrText)
        }
        return result.stdoutText
    }

    /// Run `symbrain profile remove <name> --force`.
    public func profileRemove(name: String) async throws -> String {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        let result = try await runner.run(binary, arguments: preferredArguments(["profile", "remove", name, "--force"]), environment: childEnvironment)
        guard result.exitCode == 0 else {
            throw CLIRunnerError.executionFailed(code: result.exitCode, fullStderr: result.stderrText)
        }
        return result.stdoutText
    }

    // MARK: - install / uninstall

    /// Run `symbrain install --harness <harness> --profile <profile> [--dry-run]`.
    public func install(harness: String, profile: String, dryRun: Bool = false) async throws -> String {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        var args = ["install", "--harness", harness, "--profile", profile]
        if dryRun { args.append("--dry-run") }
        let result = try await runner.run(binary, arguments: preferredArguments(args), environment: childEnvironment)
        guard result.exitCode == 0 else {
            throw CLIRunnerError.executionFailed(code: result.exitCode, fullStderr: result.stderrText)
        }
        return result.stdoutText
    }

    /// Run `symbrain uninstall --harness <harness> [--dry-run]`.
    public func uninstall(harness: String, dryRun: Bool = false) async throws -> String {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        var args = ["uninstall", "--harness", harness]
        if dryRun { args.append("--dry-run") }
        let result = try await runner.run(binary, arguments: preferredArguments(args), environment: childEnvironment)
        guard result.exitCode == 0 else {
            throw CLIRunnerError.executionFailed(code: result.exitCode, fullStderr: result.stderrText)
        }
        return result.stdoutText
    }

    // MARK: - sync --json

    /// Run `symbrain sync --json [--dry-run] --project <directory>` and decode
    /// the result.
    ///
    /// The CLI resolves every instruction target (`AGENTS.md`, `CLAUDE.md`,
    /// `.cursor/rules/symbrain.mdc`) and the project instruction file against
    /// `--project`, which defaults to the process's working directory
    /// (`brain/rust/symbrain-cli/src/sync_cli.rs:118,238`). A GUI app's own
    /// working directory is arbitrary (`/` when launched from Finder), so the
    /// directory is a required argument here and is always passed explicitly.
    ///
    /// Known gap (A2.4-fix I2): the child still inherits the app's working
    /// directory, because `CLIRunner` (CoreKit 0.23.0, `CLIRunner.swift:273-296`)
    /// has no working-directory parameter, and the CLI reads the skills
    /// disabled-target file `.symskills.toml` from its working directory
    /// (`skills_cli.rs:78-85`, `skills_cli/env.rs:56-67`) with no override.
    /// Passing `--project` therefore does not make the skills half
    /// independent of the cwd; that needs a CoreKit change (see
    /// `docs/one-app/screens.md`, Harnesses).
    public func sync(dryRun: Bool, projectDirectory: String) async throws -> SyncSummary {
        guard let binary = resolveBinary() else {
            throw CLIRunnerError.binaryNotFound(tool: resolvedToolName)
        }
        var args = ["sync", "--json"]
        if dryRun { args.append("--dry-run") }
        args += ["--project", projectDirectory]
        return try await runner.runDecoding(
            SyncSummary.self,
            executable: binary,
            arguments: preferredArguments(args),
            environment: childEnvironment
        )
    }
}
#endif
