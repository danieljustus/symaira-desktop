import Foundation
import SymairaUpdateCheck

/// What the Settings About block and the Agents tab need to know about the
/// `symbrain` this app talks to, kept on the Agents side so Workspace code
/// never names the connection (`AgentBoundaryTests`).
enum BrainAboutLocation {
    /// `symbrain` as the Agents connection would find it. With the Agents
    /// area hidden nothing runs (the same rule as the Agents settings tab); an
    /// override that is not usable is reported and never replaced.
    @MainActor
    static func location(areaMode: AgentsAreaMode, override: BrainBinaryOverride, resolve: () -> URL?) -> ToolLocation {
        if areaMode == .off {
            return .notChecked("Not checked: the Agents area is hidden.")
        }
        if let reason = override.reason { return .unavailable(reason) }
        guard let binary = resolve() else {
            return .unavailable("symbrain was not found. " + BrainConnection.installHint)
        }
        return .found(binary)
    }

    /// The location for the running app.
    @MainActor
    static func live(defaults: UserDefaults = .standard) -> ToolLocation {
        let connection = BrainConnection.shared
        return location(
            areaMode: AgentsAreaMode.stored(in: defaults),
            override: BrainBinaryOverride.validate(connection.binaryPathOverride),
            resolve: { connection.client.resolveBinary() })
    }
}

/// Whether the `symbrain` this app talks to belongs to the same release and
/// speaks the JSON schema the app reads. The answer is a notice, never a
/// block: the Agents pages keep working and report their own errors.
enum BrainCompatibility {
    /// The `symbrain` JSON schema this app reads (`schema_version` of `version --json`).
    static let expectedSchemaVersion = 1

    /// Why the app and `symbrain` may not fit together, or nil when they do
    /// (or when a version cannot be compared, as with a development build).
    static func notice(appVersion: String, brainVersion: String, brainSchemaVersion: Int) -> String? {
        var parts: [String] = []
        if brainSchemaVersion != expectedSchemaVersion {
            parts.append(
                "symbrain reports JSON schema \(brainSchemaVersion); this app reads schema "
                    + "\(expectedSchemaVersion), so some pages may not read its answers.")
        }
        if let app = StableVersion(appVersion), let cli = StableVersion(brainVersion),
            app.major != cli.major || app.minor != cli.minor
        {
            parts.append("symbrain \(brainVersion) is from a different release than this app (\(appVersion)).")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ") + " Update whichever is older, for example with `brew upgrade symbrain`."
    }
}
