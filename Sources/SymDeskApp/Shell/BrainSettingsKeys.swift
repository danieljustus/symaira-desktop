import Foundation

/// Preference keys of the Agents area and the Brain connection. All live in
/// the standard defaults domain of `com.symaira.desktop`; none is a secret.
enum AgentsPreferenceKey {
    /// `AgentsAreaMode` raw value: `automatic` (default), `on` or `off`.
    static let areaMode = "agents.areaMode"
    /// Cached result of the last detection probe, so the first frame of the
    /// next launch is already right without waiting for a process.
    static let detected = "agents.detected"
    static let detectedAt = "agents.detectedAt"
    /// Path of the `symbrain` binary the user chose. Empty or absent means
    /// "find it" (app bundle, PATH, Homebrew). Brain's own key was
    /// `binaryPathOverride`; the one-time migration (A5) copies it here.
    static let binaryPathOverride = "brain.binaryPathOverride"
}

/// Whether the Agents area has pages that can be shown.
///
/// A2.2 ships the shell without Brain pages, so in every release build the
/// area is not available: nothing is drawn, no probe runs. A Debug build
/// shows the area (with an empty state) when launched with
/// `-agents.debugArea YES`; the launch argument lives in the argument domain
/// and is never persisted. A2.3 replaces the body of `pagesAvailable` with
/// `true`.
enum AgentsAreaGate {
    static let debugFlagKey = "agents.debugArea"

    static let isDebugBuild: Bool = {
        #if DEBUG
            true
        #else
            false
        #endif
    }()

    static func pagesAvailable(flag: Bool, isDebugBuild: Bool = AgentsAreaGate.isDebugBuild) -> Bool {
        isDebugBuild && flag
    }

    static func pagesAvailable(defaults: UserDefaults = .standard) -> Bool {
        pagesAvailable(flag: defaults.bool(forKey: debugFlagKey))
    }
}
