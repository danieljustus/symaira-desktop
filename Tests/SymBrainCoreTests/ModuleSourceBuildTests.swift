import Foundation
import Testing
@testable import SymBrainCore

@Suite("Module source checkout")
struct ModuleSourceBuildTests {
    @Test func canonicalizesAndValidatesAWorktreeRoot() throws {
        let workspace = symBrainTestTemporaryDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let checkout = workspace.appendingPathComponent("brain", isDirectory: true)
        try createCheckout(at: checkout, gitMetadata: .worktreeFile)
        let alias = workspace.appendingPathComponent("checkout-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)

        let validated = try ModuleSourceBuild.canonicalSourceRoot(validating: alias)

        #expect(validated.path == checkout.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    @Test func acceptsBrainAsASubdirectoryOfAnEnclosingCheckout() throws {
        let workspace = symBrainTestTemporaryDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        // `<desktop>/brain`: the Git metadata sits one level above the Brain root.
        let enclosing = workspace.appendingPathComponent("desktop", isDirectory: true)
        try FileManager.default.createDirectory(
            at: enclosing.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let checkout = enclosing.appendingPathComponent("brain", isDirectory: true)
        try createCheckout(at: checkout, gitMetadata: GitMetadata.none)

        let validated = try ModuleSourceBuild.canonicalSourceRoot(validating: checkout)

        #expect(validated.path == checkout.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    @Test func acceptsBrainInsideALinkedWorktreeOfAnEnclosingCheckout() throws {
        let workspace = symBrainTestTemporaryDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let enclosing = workspace.appendingPathComponent("desktop-worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: enclosing, withIntermediateDirectories: true)
        try Data("gitdir: /tmp/desktop/.git/worktrees/test\n".utf8)
            .write(to: enclosing.appendingPathComponent(".git"))
        let checkout = enclosing.appendingPathComponent("brain", isDirectory: true)
        try createCheckout(at: checkout, gitMetadata: GitMetadata.none)

        #expect(throws: Never.self) {
            _ = try ModuleSourceBuild.canonicalSourceRoot(validating: checkout)
        }
    }

    @Test func rejectsADirectoryWithoutGitMetadataAtOrAboveIt() throws {
        let workspace = symBrainTestTemporaryDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let checkout = workspace.appendingPathComponent("brain", isDirectory: true)
        try createCheckout(at: checkout, gitMetadata: GitMetadata.none)
        // The scratch location itself may live inside a repository; the rule
        // under test only applies when no ancestor carries Git metadata.
        guard !ModuleSourceBuild.hasGitMetadata(at: workspace) else { return }

        do {
            _ = try ModuleSourceBuild.canonicalSourceRoot(validating: checkout)
            Issue.record("Expected a directory outside any Git work tree to be rejected.")
        } catch let error as ModuleSourceBuild.ValidationError {
            #expect(error == .missingGitMetadata)
        }
    }

    @Test func rejectsCheckoutMissingRequiredModuleMarker() throws {
        let workspace = symBrainTestTemporaryDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let checkout = workspace.appendingPathComponent("brain", isDirectory: true)
        try createCheckout(at: checkout, gitMetadata: .directory)
        try FileManager.default.removeItem(at: checkout.appendingPathComponent("scope/Package.swift"))

        do {
            _ = try ModuleSourceBuild.canonicalSourceRoot(validating: checkout)
            Issue.record("Expected a checkout missing scope/Package.swift to be rejected.")
        } catch let error as ModuleSourceBuild.ValidationError {
            #expect(error == .missingFile("scope/Package.swift"))
        }
    }

    @Test func buildsSetupArgumentsInCLIOrder() {
        let sourceRoot = URL(fileURLWithPath: "/Volumes/Symaira Brain/checkout")

        #expect(
            ModuleSourceBuild.setupArguments(module: "scope", sourceRoot: sourceRoot)
                == ["setup", "--from-source", sourceRoot.path, "--modules", "scope", "--json"]
        )
        #expect(
            ModuleSourceBuild.copyableSetupCommand(module: "scope", sourceRoot: sourceRoot)
                == "symaira agents setup --from-source '/Volumes/Symaira Brain/checkout' --modules scope --json"
        )
        #expect(
            ModuleSourceBuild.copyableSetupCommand(module: "operate", sourceRoot: nil)
                == "symaira agents setup --from-source '<select-brain-source-checkout>' --modules operate --json"
        )
    }

    @Test func quotesApostrophesInCopyableSourcePath() {
        let sourceRoot = URL(fileURLWithPath: "/Volumes/Daniel's Brain/checkout")

        #expect(
            ModuleSourceBuild.copyableSetupCommand(module: "operate", sourceRoot: sourceRoot)
                == "symaira agents setup --from-source '/Volumes/Daniel'\"'\"'s Brain/checkout' --modules operate --json"
        )
    }

    private enum GitMetadata {
        case none
        case directory
        case worktreeFile
    }

    private func createCheckout(at root: URL, gitMetadata: GitMetadata) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: root.appendingPathComponent("browse", isDirectory: true),
            withIntermediateDirectories: true
        )
        for path in ["rust/symbrain-cli/Cargo.toml", "operate/Package.swift", "scope/Package.swift", "history/Package.swift"] {
            let file = root.appendingPathComponent(path)
            try fileManager.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("marker".utf8).write(to: file)
        }
        let gitMetadataURL = root.appendingPathComponent(".git")
        switch gitMetadata {
        case .none:
            break
        case .directory:
            try fileManager.createDirectory(at: gitMetadataURL, withIntermediateDirectories: true)
        case .worktreeFile:
            try Data("gitdir: /tmp/brain/.git/worktrees/test\n".utf8).write(to: gitMetadataURL)
        }
    }
}
