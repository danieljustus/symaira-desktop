import Foundation
import Testing
@testable import SymBrainCore

/// Tests for SyncViewModel sync-mode semantics (#148, #147). The project
/// directory is explicit, chosen by the user and never the process's working
/// directory or the home folder (A2.4, A2.4-fix I1).
///
/// Isolation (A2.4-fix I4): no test here can start a real `symbrain`. The
/// client has no bundle, no PATH and no extra directories, so it finds nothing
/// (`theClientCanNeverLocateABinary` proves it), and every sync runs in a
/// temporary project folder created for the test.
@MainActor
struct SyncViewModelTests {
    /// A client that can never locate the CLI binary: no host bundle (the
    /// default `Bundle.main` would search `Contents/Resources` of whatever
    /// hosts the tests, which will ship `symbrain`), no PATH, no Homebrew
    /// prefixes. Every sync() attempt fails fast and observably
    /// (isBinaryNotFound/errorMessage) without touching the filesystem.
    private func makeClient() -> SymBrainClient {
        SymBrainClient(searchPATH: "", extraDirectories: [], bundle: nil)
    }

    /// An existing, temporary project folder.
    private func makeProject() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "sync-vm-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @Test func theClientCanNeverLocateABinary() {
        let client = makeClient()
        #expect(client.resolveBinary() == nil)
        #expect(client.locator.searchPATH.isEmpty)
        #expect(client.locator.extraDirectories.isEmpty)
        #expect(client.locator.userOverride == nil)
    }

    private func makeSummary() throws -> SyncSummary {
        let json = """
        {"targets": [{"name": "claude", "path": "./CLAUDE.md", "status": "dry-run", "message": "would update"}], "skills": []}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(SyncSummary.self, from: Data(json.utf8))
    }

    // MARK: - #148: dry-run toggle must never trigger a live sync

    @Test func leavingDryRunOnlyClearsPreviewAndNeverSyncs() async throws {
        let vm = SyncViewModel(client: makeClient(), projectDirectory: try makeProject())
        vm.syncSummary = try makeSummary()

        await vm.dryRunChanged(to: false)

        // Stale preview cleared...
        #expect(vm.syncSummary == nil)
        // ...and no sync attempt happened. A sync() attempt would surface
        // the missing-binary error on this client.
        #expect(vm.errorMessage == nil)
        #expect(vm.errorDetail == nil)
        #expect(vm.isBinaryNotFound == false)
        #expect(vm.isLoading == false)
    }

    @Test func enteringDryRunRefreshesPreview() async throws {
        let vm = SyncViewModel(client: makeClient(), projectDirectory: try makeProject())

        await vm.dryRunChanged(to: true)

        // A sync attempt was made (it fails here only because no binary
        // exists), proving entering dry-run refreshes the preview.
        #expect(vm.errorMessage != nil)
        #expect(vm.isBinaryNotFound == true)
    }

    @Test func everyLiveSyncRequiresItsOwnConfirmation() async throws {
        let vm = SyncViewModel(client: makeClient(), projectDirectory: try makeProject())

        // Dry-run previews are always safe and run immediately.
        #expect(vm.dryRun == true)
        #expect(vm.canSyncImmediately == true)
        #expect(vm.liveSyncArmed == false)

        // Leaving dry-run changes the mode only; live sync now needs
        // an explicit confirmation before it may run.
        vm.dryRun = false
        #expect(vm.canSyncImmediately == false)

        // Unconfirmed, a live sync is refused: no attempt, no error.
        await vm.sync()
        #expect(vm.errorMessage == nil)
        #expect(vm.isBinaryNotFound == false)

        // One confirmation allows one run (it fails here only because no
        // binary exists, which proves the attempt happened) and is used up.
        vm.confirmLiveSync()
        #expect(vm.liveSyncArmed == true)
        await vm.sync()
        #expect(vm.isBinaryNotFound == true)
        #expect(vm.liveSyncArmed == false)
        #expect(vm.canSyncImmediately == false)
    }

    @Test func clearPreviewResetsErrorStateToo() async throws {
        let vm = SyncViewModel(client: makeClient(), projectDirectory: try makeProject())
        await vm.sync() // fails: binary missing

        #expect(vm.errorMessage != nil)
        #expect(vm.isBinaryNotFound == true)

        vm.clearPreview()

        #expect(vm.syncSummary == nil)
        #expect(vm.errorMessage == nil)
        #expect(vm.errorDetail == nil)
        #expect(vm.isBinaryNotFound == false)
    }

    // MARK: - #147: target path display

    @Test func noFolderIsChosenByDefaultNeitherHomeNorTheWorkingDirectory() async {
        let vm = SyncViewModel(client: makeClient())
        #expect(vm.projectDirectory == nil)
        #expect(vm.projectStatus == .notChosen)
        #expect(!vm.canSync)
        // Not even a dry run starts: a started attempt would surface the
        // missing-binary error on this client.
        await vm.sync()
        #expect(vm.errorMessage == nil)
        #expect(!vm.isBinaryNotFound)
        #expect(!vm.isLoading)
    }

    @Test func aMissingFolderIsReportedAndStartsNothing() async throws {
        let project = try makeProject()
        let vm = SyncViewModel(client: makeClient(), projectDirectory: project)
        #expect(vm.projectStatus == .ready(project))
        try FileManager.default.removeItem(atPath: project)
        // Checked on every use: the folder vanished after it was chosen.
        #expect(vm.projectStatus == .missing(project))
        #expect(!vm.canSync)
        await vm.sync()
        #expect(!vm.isBinaryNotFound, "no attempt was made")
    }

    @Test func aFileOrARelativePathIsNotAFolder() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "sync-vm-file-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(SyncViewModel.status(of: file.path) == .missing(file.path))
        #expect(SyncViewModel.status(of: "relative/folder") == .missing("relative/folder"))
        #expect(SyncViewModel.status(of: "") == .notChosen)
        #expect(SyncViewModel.status(of: nil) == .notChosen)
        #expect(SyncViewModel.status(of: "  ") == .notChosen)
    }

    @Test func choosingAFolderClearsTheStalePreviewAndVoidsTheConfirmation() async throws {
        let first = try makeProject()
        let second = try makeProject()
        let vm = SyncViewModel(client: makeClient(), projectDirectory: first)
        vm.syncSummary = try makeSummary()
        vm.dryRun = false
        vm.confirmLiveSync()
        #expect(vm.liveSyncArmed)

        #expect(vm.selectProject(second))

        #expect(vm.projectDirectory == second)
        #expect(vm.syncSummary == nil)
        #expect(!vm.liveSyncArmed, "a confirmation for one folder does not cover another")
        await vm.sync()
        #expect(!vm.isBinaryNotFound, "the unconfirmed live sync did not start")
    }

    @Test func aConfirmationIsBoundToTheFolderItWasGivenFor() throws {
        let vm = SyncViewModel(client: makeClient(), projectDirectory: nil)
        vm.confirmLiveSync()
        #expect(!vm.liveSyncArmed, "nothing to confirm without a folder")
        _ = vm.selectProject(try makeProject())
        vm.confirmLiveSync()
        #expect(vm.liveSyncArmed)
    }

    @Test func displayPathResolvesRelativeTargetsAgainstTheProjectDirectory() {
        let cwd = "/Users/example"
        let vm = SyncViewModel(client: makeClient(), projectDirectory: cwd) // not required to exist for display

        let rootTarget = SyncTargetStatus(
            name: "claude",
            path: "./CLAUDE.md",
            status: "dry-run",
            message: nil
        )
        let resolvedRoot = vm.displayPath(for: rootTarget)
        #expect(resolvedRoot.hasPrefix("/"))
        #expect(resolvedRoot.hasPrefix(cwd))
        #expect(resolvedRoot.hasSuffix("/CLAUDE.md"))

        let nestedTarget = SyncTargetStatus(
            name: "cursor",
            path: ".cursor/rules/symbrain.mdc",
            status: "dry-run",
            message: nil
        )
        let resolvedNested = vm.displayPath(for: nestedTarget)
        #expect(resolvedNested.hasPrefix(cwd))
        #expect(resolvedNested.hasSuffix("/.cursor/rules/symbrain.mdc"))
    }

    @Test func displayPathPassesThroughAbsolutePaths() {
        let vm = SyncViewModel(client: makeClient(), projectDirectory: "/Users/example")
        let target = SyncTargetStatus(
            name: "agents",
            path: "/path/.agents.md",
            status: "updated",
            message: nil
        )

        #expect(vm.displayPath(for: target) == "/path/.agents.md")
    }
}
