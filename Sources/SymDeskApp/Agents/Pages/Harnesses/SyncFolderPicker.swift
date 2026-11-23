#if os(macOS)
import AppKit

/// The folder picker behind Harnesses ▸ Sync Folder. Directories only: the
/// chosen folder is where `symbrain sync --project` resolves and writes its
/// instruction files, so it is always the user's explicit choice.
@MainActor
enum SyncFolderPicker {
    /// Runs the open panel; `nil` when the user cancels.
    static func choose(startingAt current: String?) -> String? {
        let panel = NSOpenPanel()
        panel.title = "Choose Sync Folder"
        panel.message = "Sync Harnesses writes AGENTS.md, CLAUDE.md and similar instruction files into this folder."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let current, !current.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }
}
#endif
