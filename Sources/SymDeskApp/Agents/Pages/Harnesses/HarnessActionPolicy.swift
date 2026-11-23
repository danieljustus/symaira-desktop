import SymBrainCore

/// When the Harnesses page asks before it writes, and what the button says.
///
/// Every action that rewrites a file the user owns names its verb on the
/// confirming button (NN-8): a live sync, an install over an existing
/// config, an uninstall. A preview (dry run) never asks.
enum HarnessInstallPolicy {
    static let installVerb = "Install Profile"
    static let uninstallVerb = "Uninstall"
    static let liveSyncVerb = "Run Live Sync"

    /// An install into a harness whose config file already exists rewrites
    /// that file (it adds or replaces the `symbrain` entry), so it is
    /// confirmed. Only an install that creates a new file runs at once.
    static func needsConfirmation(_ harness: HarnessStatus) -> Bool {
        harness.configFound
    }

    /// The live-sync alert. It names the folder the instruction files are
    /// written into; that folder is always passed to `symbrain sync --project`
    /// and is never the app's own working directory.
    static func liveSyncMessage(projectDirectory: String) -> String {
        "Dry Run is off, so this writes instruction files such as AGENTS.md, CLAUDE.md and "
            + ".cursor/rules/symbrain.mdc into \(projectDirectory), syncs skills into your harnesses and "
            + "can overwrite existing harness configuration."
    }
}

enum ProfileDeletePolicy {
    static let verb = "Delete Profile"
}
