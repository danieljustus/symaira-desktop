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
    /// Harnesses ▸ Dry Run switch. On by default and unless a stored `false`
    /// says otherwise. Brain's own key was `syncDryRun`; the one-time
    /// migration (A5) copies only a stored `true` (least privilege): a live
    /// setting never carries over from the old app.
    static let syncDryRun = "brain.syncDryRun"

    /// Harnesses ▸ Sync Folder: the folder the user chose for `symbrain sync
    /// --project`. Absent or empty means none was chosen, and then no sync
    /// (dry run or live) runs: there is no default (A2.4-fix I1). The folder is
    /// checked again on every use, because it can vanish.
    static let syncProjectDirectory = "brain.syncProjectDirectory"

    /// The persisted Dry Run choice. Only a stored `false` turns it off.
    static func isSyncDryRun(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: syncDryRun) as? Bool ?? true
    }

    /// The remembered sync folder, or `nil` when none was chosen. Not checked
    /// against the file system here; `SyncViewModel.status(of:)` does that.
    static func storedSyncProjectDirectory(in defaults: UserDefaults = .standard) -> String? {
        guard let path = defaults.string(forKey: syncProjectDirectory), !path.isEmpty else { return nil }
        return path
    }

    static func setSyncProjectDirectory(_ path: String?, in defaults: UserDefaults = .standard) {
        if let path, !path.isEmpty {
            defaults.set(path, forKey: syncProjectDirectory)
        } else {
            defaults.removeObject(forKey: syncProjectDirectory)
        }
    }
}
