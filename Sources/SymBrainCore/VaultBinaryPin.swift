// VaultBinaryPin — D1's pinned binary and its code requirement.
//
// Design r9 §7.4 D1 / §4.2.9: the app resolves `symvault` from a **pinned
// list only** — no user override, no `PATH` entry, no app-bundle or
// executable-directory guess — and checks the code requirement on the
// **resolved real path** with Team `M4744F3TAA` and the one executable
// identifier §4.2.9 records. HK0 step 10 fixed that identifier once for the
// CLI's own bundle-path check, this requirement and the helper's XPC peer
// check: the HK1-signed CLI reports `com.symaira.symvault`, so that is the only
// accepted value. There is no fallback to the old Developer-ID CLI identifier
// `symvault` (installed by symvault <= 0.25.0): Symaira v0.17.0 ships together
// with symvault >= 0.26.0 installed from the cask. A rejection disables the
// value features without retrying and without falling through to the next
// candidate: the first binary that exists is the one that must pass.
//
// Discovery and verification are injected so the states are unit-testable
// without a signed binary. The defaults use SymairaToolKit's `BinaryLocator`
// (secure directory + valid signature chain) and a `SecStaticCode` requirement.

#if os(macOS)
import Darwin
import Foundation
import Security
import SymairaToolKit

/// Whether the candidate itself exists without following its final symlink.
public enum VaultCandidateEntry: Sendable {
    case present
    case absent
    case unreadable
}

/// A binary that passed the pin.
public struct VaultPinnedBinary: Sendable, Equatable {
    /// The resolved real path the requirement was checked on.
    public let path: String
    /// The candidate that was found, before symlink resolution.
    public let requestedPath: String
    /// What the static check actually validated: the code identity (`cdhash`)
    /// of the file at `path`. The running child must report the same identity
    /// before its output may be used.
    public let identity: VaultCodeIdentity?

    public init(path: String, requestedPath: String, identity: VaultCodeIdentity? = nil) {
        self.path = path
        self.requestedPath = requestedPath
        self.identity = identity
    }

    public var url: URL { URL(fileURLWithPath: path) }
}

/// The result of resolving the pin.
public enum VaultBinaryResolution: Sendable, Equatable {
    case missing
    case pinned(VaultPinnedBinary)
    case rejected(requestedPath: String, realPath: String, reason: VaultBinaryRejection)

    public var binary: VaultPinnedBinary? {
        if case .pinned(let binary) = self { return binary }
        return nil
    }

    public var isMissing: Bool {
        if case .missing = self { return true }
        return false
    }
}

/// What the code-signature probe learned about one executable.
public struct VaultPinProbe: Sendable, Equatable {
    /// The pinned requirement (`identifier` + Team `M4744F3TAA`, anchored at
    /// Apple) was satisfied.
    public let requirementSatisfied: Bool
    public let teamIdentifier: String?
    public let identifier: String?
    /// The static code directory hash (`kSecCodeInfoUnique`) of exactly the
    /// file that was checked. `nil` when the identity could not be read, which
    /// refuses the candidate: there is nothing to bind a running child to.
    public let cdhash: String?

    public init(
        requirementSatisfied: Bool,
        teamIdentifier: String?,
        identifier: String?,
        cdhash: String? = nil
    ) {
        self.requirementSatisfied = requirementSatisfied
        self.teamIdentifier = teamIdentifier
        self.identifier = identifier
        self.cdhash = cdhash
    }
}

/// The pinned `symvault` binary (design §4.2.9, §7.4 D1).
public struct VaultBinaryPin: Sendable {
    /// The Symaira Team ID (§4.2.9 D5).
    public static let teamIdentifier = "M4744F3TAA"
    /// The one executable identifier §4.2.9 records. HK0 step 10 decided the
    /// string once for the CLI's own bundle-path check, this requirement and
    /// the helper's XPC peer check; no component accepts an alternative.
    /// The HK1-signed CLI in `Symaira Vault.app` reports
    /// `com.symaira.symvault`; the old `symvault` identifier is rejected (fail
    /// closed). Symaira v0.17.0 ships with symvault >= 0.26.0 installed by the
    /// cask.
    public static let toolIdentifier = "com.symaira.symvault"
    /// The CLI inside the HK1 wrapper bundle.
    public static let wrapperBinaryPath = "/Applications/Symaira Vault.app/Contents/MacOS/symvault"
    /// The pinned candidates, in order: the wrapper first (HK1), then the two
    /// Homebrew prefixes. No `PATH` lookup and no user override exist.
    public static let pinnedCandidates = [
        wrapperBinaryPath,
        "/opt/homebrew/bin/symvault",
        "/usr/local/bin/symvault",
    ]

    public let candidates: [String]
    public let team: String
    public let identifier: String

    private let isExecutable: @Sendable (String) -> Bool
    private let entryStatus: @Sendable (String) -> VaultCandidateEntry
    private let resolveRealPath: @Sendable (String) -> String
    private let signatureChainValid: @Sendable (String) -> Bool
    private let probe: @Sendable (String) -> VaultPinProbe

    public init(
        candidates: [String] = VaultBinaryPin.pinnedCandidates,
        team: String = VaultBinaryPin.teamIdentifier,
        identifier: String = VaultBinaryPin.toolIdentifier,
        entryStatus: @escaping @Sendable (String) -> VaultCandidateEntry = VaultBinaryPin.defaultEntryStatus,
        isExecutable: @escaping @Sendable (String) -> Bool = VaultBinaryPin.defaultIsExecutable,
        resolveRealPath: @escaping @Sendable (String) -> String = VaultBinaryPin.defaultRealPath,
        signatureChainValid: @escaping @Sendable (String) -> Bool = VaultBinaryPin.defaultSignatureChainValid,
        probe: @escaping @Sendable (String) -> VaultPinProbe = VaultBinaryPin.defaultProbe
    ) {
        self.candidates = candidates
        self.team = team
        self.identifier = identifier
        self.entryStatus = entryStatus
        self.isExecutable = isExecutable
        self.resolveRealPath = resolveRealPath
        self.signatureChainValid = signatureChainValid
        self.probe = probe
    }

    /// Resolves the first pinned candidate whose filesystem entry exists and
    /// checks the code requirement on its real path.
    ///
    /// The first *existing* candidate decides: a candidate that is present but
    /// not an executable regular file is a refusal, not an absence, so a
    /// stripped wrapper cannot be bypassed by falling through to Homebrew. Only
    /// a genuinely absent candidate advances to the next pinned path. A refusal
    /// is final for this resolution.
    public func resolve() -> VaultBinaryResolution {
        for candidate in candidates {
            switch entryStatus(candidate) {
            case .absent:
                continue
            case .unreadable:
                return .rejected(requestedPath: candidate, realPath: candidate, reason: .pathUnreadable)
            case .present:
                break
            }
            guard isExecutable(candidate) else {
                return .rejected(
                    requestedPath: candidate,
                    realPath: resolveRealPath(candidate),
                    reason: .notExecutable
                )
            }
            let real = resolveRealPath(candidate)
            guard signatureChainValid(real) else {
                return .rejected(requestedPath: candidate, realPath: real, reason: .requirementUnsatisfied)
            }
            let truth = probe(real)
            guard truth.requirementSatisfied else {
                return .rejected(requestedPath: candidate, realPath: real, reason: .requirementUnsatisfied)
            }
            guard truth.teamIdentifier == team else {
                return .rejected(
                    requestedPath: candidate, realPath: real,
                    reason: .wrongTeam(actual: truth.teamIdentifier)
                )
            }
            guard truth.identifier == identifier else {
                return .rejected(
                    requestedPath: candidate, realPath: real,
                    reason: .wrongIdentifier(actual: truth.identifier)
                )
            }
            guard let cdhash = truth.cdhash, !cdhash.isEmpty else {
                return .rejected(
                    requestedPath: candidate, realPath: real,
                    reason: .identityUnreadable
                )
            }
            return .pinned(
                VaultPinnedBinary(
                    path: real,
                    requestedPath: candidate,
                    identity: VaultCodeIdentity(
                        path: real,
                        cdhash: cdhash,
                        teamIdentifier: truth.teamIdentifier,
                        identifier: identifier
                    )
                )
            )
        }
        return .missing
    }

    // MARK: - Default probes

    public static let defaultEntryStatus: @Sendable (String) -> VaultCandidateEntry = { path in
        var metadata = stat()
        if lstat(path, &metadata) == 0 { return .present }
        let code = errno
        return code == ENOENT || code == ENOTDIR ? .absent : .unreadable
    }

    public static let defaultIsExecutable: @Sendable (String) -> Bool = { path in
        var metadata = stat()
        return stat(path, &metadata) == 0
            && (metadata.st_mode & S_IFMT) == S_IFREG
            && FileManager.default.isExecutableFile(atPath: path)
    }

    public static let defaultRealPath: @Sendable (String) -> String = { path in
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// The signature chain must validate and the containing directory must be
    /// secure. `BinaryLocator` is constructed for the one directory of the
    /// resolved path only — no bundle, no executable-directory and no `PATH`
    /// hit — and with `allowUnverified: false`.
    public static let defaultSignatureChainValid: @Sendable (String) -> Bool = { realPath in
        let url = URL(fileURLWithPath: realPath)
        let locator = BinaryLocator(
            bundle: nil,
            userOverride: nil,
            searchPATH: "",
            extraDirectories: [url.deletingLastPathComponent().path]
        )
        guard let located = locator.locate(url.lastPathComponent, allowUnverified: false) else {
            return false
        }
        return located.verified
    }

    public static let defaultProbe: @Sendable (String) -> VaultPinProbe = { realPath in
        VaultBinaryPin.probe(realPath: realPath, team: teamIdentifier, identifier: toolIdentifier)
    }

    /// Checks `identifier` + Team + Apple anchor against the code object and
    /// reports the identity it actually carries.
    static func probe(realPath: String, team: String, identifier: String) -> VaultPinProbe {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: realPath) as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return VaultPinProbe(requirementSatisfied: false, teamIdentifier: nil, identifier: nil)
        }

        let requirement = VaultCodeRequirement.make(identifier: identifier, team: team)
        let satisfied: Bool
        if let requirement {
            satisfied = SecStaticCodeCheckValidity(
                staticCode,
                SecCSFlags(rawValue: kSecCSCheckAllArchitectures),
                requirement
            ) == errSecSuccess
        } else {
            satisfied = false
        }

        var signingInfo: CFDictionary?
        var teamIdentifierFound: String?
        var identifierFound: String?
        var cdhashFound: String?
        if SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo
        ) == errSecSuccess, let info = signingInfo as? [String: Any] {
            teamIdentifierFound = info[kSecCodeInfoTeamIdentifier as String] as? String
            identifierFound = info[kSecCodeInfoIdentifier as String] as? String
            cdhashFound = VaultCodeRequirement.cdhashString(info[kSecCodeInfoUnique as String])
        }

        return VaultPinProbe(
            requirementSatisfied: satisfied,
            teamIdentifier: teamIdentifierFound,
            identifier: identifierFound,
            cdhash: cdhashFound
        )
    }
}

/// The pinned binary could not be run.
public enum VaultBinaryError: Error, Equatable, Sendable, LocalizedError {
    case missing
    case rejected(VaultBinaryRejection)

    public var errorDescription: String? {
        switch self {
        case .missing:
            return "Symaira Vault is not installed."
        case .rejected(let rejection):
            return "The installed Symaira Vault binary was not accepted: \(rejection.reason)."
        }
    }
}
#endif
