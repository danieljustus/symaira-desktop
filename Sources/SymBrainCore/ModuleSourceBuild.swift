// ModuleSourceBuild — validates explicit Brain source checkouts and builds setup argv.

#if os(macOS)
import Foundation

/// Validates an explicitly selected Symaira Brain checkout and constructs the
/// corresponding `symbrain setup --from-source` invocation. This helper uses
/// only Foundation filesystem APIs: the CLI remains authoritative for Git
/// provenance and the actual module build.
public enum ModuleSourceBuild {
    /// A selected location is not structurally a Symaira Brain checkout.
    public enum ValidationError: Error, Sendable, Equatable, LocalizedError {
        case notLocalFile
        case notDirectory
        case missingDirectory(String)
        case missingFile(String)
        case missingGitMetadata

        public var errorDescription: String? {
            switch self {
            case .notLocalFile:
                "Choose a local Symaira source checkout."
            case .notDirectory:
                "The selected location is not a directory."
            case .missingDirectory(let path):
                "The selected checkout is missing the \(path) directory."
            case .missingFile(let path):
                "The selected checkout is missing \(path)."
            case .missingGitMetadata:
                "The selected directory is not inside a Git checkout or worktree."
            }
        }
    }

    /// Returns the canonical checkout root when *selectedURL* contains the
    /// module sources Brain needs. The directory must be a Git work tree: either
    /// the checkout root of a standalone Brain clone, or a subdirectory (for
    /// example `brain/` of the Desktop repository) of one. A regular clone has
    /// a `.git` directory; linked worktrees have a `.git` file beginning with
    /// `gitdir:`.
    public static func canonicalSourceRoot(validating selectedURL: URL) throws -> URL {
        guard selectedURL.isFileURL else {
            throw ValidationError.notLocalFile
        }

        let root = selectedURL.standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard isDirectory(root) else {
            throw ValidationError.notDirectory
        }
        guard isDirectory(root.appendingPathComponent("browse", isDirectory: true)) else {
            throw ValidationError.missingDirectory("browse")
        }
        for relativePath in ["rust/symbrain-cli/Cargo.toml", "operate/Package.swift", "scope/Package.swift", "history/Package.swift"] {
            guard isFile(root.appendingPathComponent(relativePath)) else {
                throw ValidationError.missingFile(relativePath)
            }
        }
        guard hasGitMetadata(at: root) else {
            throw ValidationError.missingGitMetadata
        }
        return root
    }

    /// The exact argument order expected by `symbrain setup`.
    public static func setupArguments(module: String, sourceRoot: URL) -> [String] {
        ["setup", "--from-source", sourceRoot.path, "--modules", module, "--json"]
    }

    /// A shell-safe command for the GUI's copy action. Without an explicit
    /// selection it deliberately remains a non-runnable placeholder rather
    /// than guessing a checkout from the app or environment.
    public static func copyableSetupCommand(module: String, sourceRoot: URL?) -> String {
        let rootArgument = sourceRoot.map { shellQuote($0.path) }
            ?? "'<select-brain-source-checkout>'"
        return "symaira agents setup --from-source \(rootArgument) --modules \(module) --json"
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }

    /// True when `root` or one of its ancestors carries Git metadata, which is
    /// what `git -C root rev-parse --is-inside-work-tree` decides. The CLI
    /// stays authoritative: it resolves the receiver commit with
    /// `git -C root rev-parse HEAD` and reports an error if that fails.
    static func hasGitMetadata(at root: URL) -> Bool {
        var directory = root
        while true {
            if containsGitMetadata(directory) {
                return true
            }
            let parent = directory.deletingLastPathComponent().standardizedFileURL
            if parent.path == directory.path {
                return false
            }
            directory = parent
        }
    }

    private static func containsGitMetadata(_ directory: URL) -> Bool {
        let metadata = directory.appendingPathComponent(".git")
        if isDirectory(metadata) {
            return true
        }
        guard isFile(metadata),
              let contents = try? String(contentsOf: metadata, encoding: .utf8)
        else {
            return false
        }
        return contents.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("gitdir:")
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
    }
}
#endif
