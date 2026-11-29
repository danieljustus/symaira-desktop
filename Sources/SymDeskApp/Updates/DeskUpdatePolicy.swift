import Foundation
import Security
import SymDeskCore
import SymairaUpdateCheck

/// What the app decides about a release before it lets anyone install it:
/// which asset to download, whether this installation may be replaced at all,
/// and which publisher the new build must be signed by. All of it is plain
/// data and functions so it can be tested without a network, a real
/// `/Applications` or a signed app.
///
/// Trust model (contract PB-2026-09-09 section 7): an update is installed only
/// when (1) the app was not installed by Homebrew, (2) the running app is
/// itself signed by a team, (3) the downloaded archive has the SHA-256 that the
/// release's `checksums.txt` lists for it (the file is cosign-signed in the
/// release workflow; the installer fetches it over https from the same
/// release), (4) the archive holds exactly the Desktop app (bundle identifier,
/// version) with no path or link leaving it, (5) the app has a valid signature
/// carrying the running app's own Team ID chained to Apple's root and
/// Gatekeeper accepts it, and (6) the installed copy passes the same checks
/// again after the swap (`UpdateInstaller`). A checksum alone is not publisher
/// trust (it proves the bytes are the ones the release lists, not who made
/// them), so it is one link of that chain and not a replacement for the rest.
enum DeskUpdatePolicy {
    static let owner = "danieljustus"
    /// The renamed repository. Pre-rename builds keep the old name in
    /// their binary; GitHub redirects their requests here. Asset URLs
    /// are pinned to this canonical path so a redirect cannot point at
    /// another release.
    static let repo = "symaira"
    /// `AppUpdateChecker` forms its keys as `<prefix>.autoCheckEnabled`.
    static let preferencePrefix = "com.symaira"
    static let skippedTagKey = "com.symaira.updateSkippedTag"
    /// The cask that installs the app (`homebrew-tap/Casks/symaira.rb`).
    static let caskToken = "symaira-app"
    /// The previous cask, still installed on machines that have not migrated.
    static let legacyCaskToken = "symdesk-app"
    /// What an update must be: `project.yml` `PRODUCT_BUNDLE_IDENTIFIER`.
    static let bundleIdentifier = UpdateInstaller.appBundleIdentifier
    static let releasePageURL = URL(string: "https://github.com/danieljustus/symaira/releases")!

    // MARK: - Asset

    /// `v0.13.4` or `0.13.4` becomes `0.13.4`; anything else (a tag that is
    /// not a plain stable version) is rejected, so no tag text ever ends up
    /// in a file name or a URL comparison.
    static func version(fromTag tag: String) -> String? {
        let trimmed = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) else {
            return nil
        }
        return trimmed
    }

    /// The release's app archive. `release.yml` uploads `Symaira-<version>.zip`
    /// (`ditto -c -k --keepParent Symaira.app`, stapled and notarized) next to
    /// the DMG; `UpdateInstaller` extracts a ZIP with `ditto`, so the ZIP is the
    /// installable asset. The DMG is for the cask and for people.
    static func archiveName(forTag tag: String) -> String? {
        archiveNames(forTag: tag)?.first
    }

    /// Only the shipped ZIP name. `SymDesk-<v>.zip` is a pre-rename
    /// `com.symaira.desktop` build, which `verifyApp` rejects on identity
    /// anyway; accepting it adds dead surface without a use.
    static func archiveNames(forTag tag: String) -> [String]? {
        version(fromTag: tag).map { ["Symaira-\($0).zip"] }
    }

    /// Only a file on this repository's release downloads, over https.
    static func isTrustedDownload(_ url: URL, tag: String) -> Bool {
        guard url.scheme == "https", url.host == "github.com", url.query == nil, url.fragment == nil else {
            return false
        }
        let prefix = "/\(owner)/\(repo)/releases/download/"
        return url.path.hasPrefix(prefix)
            && url.path.dropFirst(prefix.count).split(separator: "/").first.map(String.init) == tag
    }

    enum AssetChoice: Equatable {
        case archive(URL)
        /// The release has no app archive (for instance only the DMG).
        case missing
        /// An asset of that name exists but is not on this repository's release downloads.
        case untrusted
    }

    static func installAsset(in release: ReleaseInfo) -> AssetChoice {
        guard let names = archiveNames(forTag: release.tagName) else { return .missing }
        for name in names {
            guard let asset = release.assets.first(where: { $0.name == name }) else { continue }
            guard let url = URL(string: asset.browserDownloadURL), isTrustedDownload(url, tag: release.tagName) else {
                return .untrusted
            }
            return .archive(url)
        }
        return .missing
    }

    // MARK: - Installation

    /// Why this installation cannot be updated from inside the app.
    enum Block: Equatable {
        case homebrew
        case translocated
        case unsupportedInstall(InstallMethod)
        case unsigned
        case noArchive
        case untrustedArchive

        /// The reason and the next step, in the words shown next to the version.
        var note: String {
            switch self {
            case .homebrew:
                "Symaira was installed by Homebrew, which manages its updates. "
                    + "Run `brew upgrade --cask \(DeskUpdatePolicy.caskToken)` instead; "
                    + "an in-app install would replace a file Homebrew owns."
            case .translocated:
                "macOS is running the app from a temporary location. Move it to the Applications folder, "
                    + "open it from there, and check again."
            case .unsupportedInstall(let method):
                "This copy was not installed from a release (\(method.rawValue)), so the app does not replace it. "
                    + "Install the release from the download page."
            case .unsigned:
                "This build carries no developer signature, so an update cannot be checked against its publisher. "
                    + "Install a signed release from the download page."
            case .noArchive:
                "This release has no app archive the updater can install. Download the disk image from the release page."
            case .untrustedArchive:
                "The release lists its app archive at an address outside this project's release downloads. "
                    + "It is not downloaded."
            }
        }
    }

    /// Everything the install decision reads from the machine, injected so a
    /// test never touches the real disk, Homebrew or signing identity.
    struct Environment {
        var appURL: URL
        var installMethod: (String) -> InstallMethod
        var isCaskManaged: () -> Bool
        var teamIdentifier: () -> String?

        static func live(bundleURL: URL = Bundle.main.bundleURL) -> Environment {
            Environment(
                appURL: bundleURL,
                installMethod: { UpdateApplier.detectInstallMethod(at: $0) },
                isCaskManaged: { HomebrewCask.isInstalled(token: caskToken)
                    || HomebrewCask.isInstalled(token: legacyCaskToken) },
                teamIdentifier: { CodeSignature.teamIdentifier(of: bundleURL) })
        }
    }

    /// The first reason this release cannot be installed from the app, or nil.
    /// Homebrew comes first: it is the case where the answer is "use brew".
    static func block(for release: ReleaseInfo, in environment: Environment) -> Block? {
        let path = environment.appURL.path
        let method = environment.installMethod(path)
        if method == .homebrew || environment.isCaskManaged() || HomebrewCask.isInsideCaskroom(environment.appURL) {
            return .homebrew
        }
        if path.contains("/AppTranslocation/") { return .translocated }
        if !UpdateApplier.isSelfUpdateSupported(method) { return .unsupportedInstall(method) }
        if environment.teamIdentifier() == nil { return .unsigned }
        switch installAsset(in: release) {
        case .archive: return nil
        case .missing: return .noArchive
        case .untrusted: return .untrustedArchive
        }
    }
}

// MARK: - Homebrew cask receipts

/// A Homebrew cask leaves a receipt folder in its `Caskroom`; the app itself
/// is an ordinary copy in `/Applications`, so its path says nothing. A folder
/// with content for the token means Homebrew considers the app its own.
///
/// The roots checked are the two standard prefixes, `HOMEBREW_PREFIX` when the
/// process has it, and the per-user prefixes `~/homebrew`, `~/.homebrew` and
/// `~/Homebrew`. A path with a `Caskroom` component is Homebrew's as well.
/// Residual: a cask installed under another custom prefix, launched from
/// Finder (which does not pass a shell's `HOMEBREW_PREFIX`), into a normal
/// `/Applications` copy, leaves nothing here that can be read without running
/// `brew`; such an installation is not detected and Install stays offered.
/// The Updates text says Homebrew-managed installs are updated with `brew`.
enum HomebrewCask {
    static func roots(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> [String] {
        var roots = [
            "/opt/homebrew/Caskroom", "/usr/local/Caskroom",
            home + "/homebrew/Caskroom", home + "/.homebrew/Caskroom", home + "/Homebrew/Caskroom",
        ]
        if let prefix = environment["HOMEBREW_PREFIX"], !prefix.isEmpty { roots.insert(prefix + "/Caskroom", at: 0) }
        return roots
    }

    static func isInstalled(
        token: String, roots: [String] = HomebrewCask.roots(), fileManager: FileManager = .default
    ) -> Bool {
        roots.contains { root in
            let folder = root + "/" + token
            guard let entries = try? fileManager.contentsOfDirectory(atPath: folder) else { return false }
            return !entries.isEmpty
        }
    }

    /// The app (or what it resolves to) lives inside a Caskroom.
    static func isInsideCaskroom(_ url: URL) -> Bool {
        url.pathComponents.contains("Caskroom")
            || url.resolvingSymlinksInPath().pathComponents.contains("Caskroom")
    }
}

// MARK: - Code signature

/// The Team ID in an app's code signature, read with the Security framework.
/// For the running app this is the publisher an update must come from; the
/// release workflow signs with a Developer ID certificate held as a secret
/// (`release.yml`, "Import Developer ID certificate"), so the Team ID is not
/// written into the source.
enum CodeSignature {
    /// Nil for an unsigned or ad-hoc build, for a path that cannot be read
    /// and for any value that is not a Team ID.
    static func teamIdentifier(of url: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
            let code = staticCode
        else { return nil }
        var information: CFDictionary?
        guard
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
            let values = information as? [String: Any],
            let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
            UpdateInstaller.isTeamIdentifier(team)
        else { return nil }
        return team
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
