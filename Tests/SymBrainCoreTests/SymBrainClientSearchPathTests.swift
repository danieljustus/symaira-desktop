import Foundation
import Testing

@testable import SymBrainCore

/// Where `SymBrainClient` looks for `symbrain` (shared by the Brain app and
/// the Desktop app). A directory that is not absolute resolves against the
/// current working directory of whatever started the app, so it is never
/// searched; `~` means the user's home.
struct SymBrainClientSearchPathTests {
    @Test func relativeAndEmptyPATHEntriesAreNotSearched() {
        let client = SymBrainClient(
            searchPATH: ".:bin::/usr/bin:./local:/bin", extraDirectories: [], bundle: nil)
        #expect(client.locator.searchPATH == "/usr/bin:/bin")
    }

    @Test func aPATHWithOnlyRelativeEntriesSearchesNothing() {
        let client = SymBrainClient(searchPATH: ".:bin", extraDirectories: [], bundle: nil)
        #expect(client.locator.searchPATH == "")
    }

    @Test func tildeInAnExtraDirectoryMeansTheHomeDirectory() {
        let client = SymBrainClient(
            searchPATH: "",
            extraDirectories: ["~/.symaira/bin", "/opt/homebrew/bin"], bundle: nil)
        #expect(
            client.locator.extraDirectories == [NSHomeDirectory() + "/.symaira/bin", "/opt/homebrew/bin"])
    }

    @Test func relativeExtraDirectoriesAreDropped() {
        let client = SymBrainClient(
            searchPATH: "", extraDirectories: ["bin", "./tools", "~user/bin", "/usr/local/bin"],
            bundle: nil)
        #expect(client.locator.extraDirectories == ["/usr/local/bin"])
    }

    // MARK: - The managed directory

    @Test func theManagedDirectoryIsSearchedUnderTheGivenHome() throws {
        let home = symBrainTestTemporaryDirectory()
            .appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true)
        let bin = home.appendingPathComponent(".symaira/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let stub = bin.appendingPathComponent("symbrain")
        try "#!/bin/sh\nexit 0\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let client = SymBrainClient(
            searchPATH: "", extraDirectories: ["~/.symaira/bin"], bundle: nil, home: home.path)
        #expect(client.locator.extraDirectories == [bin.path])
        #expect(client.resolveBinary()?.path == stub.path)
    }

    @Test func anExplicitOverrideMustStillBeAnExecutableFile() throws {
        let folder = symBrainTestTemporaryDirectory()
            .appendingPathComponent("override-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("symaira")
        try "#!/bin/sh\nexit 0\n".write(to: stub, atomically: true, encoding: .utf8)

        let client = SymBrainClient(
            userOverride: stub, searchPATH: "", extraDirectories: [], bundle: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stub.path)
        #expect(client.resolveBinary() == nil, "a non-executable override is not a binary")
        #expect(client.binarySearchDiagnostic.contains("not found"))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        #expect(client.resolveBinary()?.path == stub.path)
        #expect(client.binarySearchDiagnostic.contains("found"))
    }

    @Test func expandingTildeOnlyTouchesAHomePrefix() {
        #expect(SymBrainClient.expandingTilde("~", home: "/h") == "/h")
        #expect(SymBrainClient.expandingTilde("~/bin", home: "/h") == "/h/bin")
        #expect(SymBrainClient.expandingTilde("~other/bin", home: "/h") == "~other/bin")
        #expect(SymBrainClient.expandingTilde("/a/~/b", home: "/h") == "/a/~/b")
        #expect(SymBrainClient.expandingTilde("rel", home: "/h") == "rel")
    }

    /// One-release CLI handover: the unified binary wins when both are
    /// installed; the old binary still resolves and keeps its argument vector.
    @Test func unifiedCLIIsPreferredAndLegacyBinaryIsAFallback() throws {
        let home = symBrainTestTemporaryDirectory()
            .appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true)
        let bin = home.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let new = bin.appendingPathComponent("symaira")
        let old = bin.appendingPathComponent("symbrain")
        for stub in [new, old] {
            try "#!/bin/sh\nexit 0\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
        let client = SymBrainClient(searchPATH: "", extraDirectories: [bin.path], bundle: nil, home: home.path)
        #expect(client.resolveBinary()?.path == new.path)
        #expect(client.usesUnifiedCLI)
        #expect(client.preferredArguments(["status"]) == ["agents", "status"])
        #expect(client.resolvedToolName == "symaira agents")

        try FileManager.default.removeItem(at: new)
        #expect(client.resolveBinary()?.path == old.path)
        #expect(!client.usesUnifiedCLI)
        #expect(client.preferredArguments(["status"]) == ["status"])
        #expect(client.resolvedToolName == "symbrain")
    }
}
