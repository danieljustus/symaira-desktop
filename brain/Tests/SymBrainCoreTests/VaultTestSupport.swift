import Foundation
@testable import SymBrainCore

/// Test support for the pinned vault binary.
///
/// The D1 pin resolves a fixed list and checks a code requirement, so a test
/// fixture cannot reach it through a user override. These helpers keep the real
/// script fixtures (they run through the shared `CLIRunner`) and fake only the
/// provenance: the fixture path is the sole candidate, it is executable, and it
/// reports the pinned team and identifier.

/// A pin that accepts exactly `binary` and reports the Symaira identity.
func scriptedVaultPin(_ binary: URL) -> VaultBinaryPin {
    VaultBinaryPin(
        candidates: [binary.path],
        fileExists: { FileManager.default.fileExists(atPath: $0) },
        isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
        resolveRealPath: { $0 },
        signatureChainValid: { _ in true },
        probe: { _ in
            VaultPinProbe(
                requirementSatisfied: true,
                teamIdentifier: VaultBinaryPin.teamIdentifier,
                identifier: VaultBinaryPin.toolIdentifier,
                cdhash: "scripted-fixture-cdhash"
            )
        }
    )
}

/// A client whose only binary is the script at `binary`.
func scriptedVaultClient(_ binary: URL) -> VaultClient {
    VaultClient(pin: scriptedVaultPin(binary))
}

/// Writes `script` as an executable `symvault` in `directory` and returns it.
func scriptedVaultBinary(_ script: String, in directory: URL) throws -> URL {
    let binary = directory.appendingPathComponent("symvault")
    try Data(script.utf8).write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    return binary
}
