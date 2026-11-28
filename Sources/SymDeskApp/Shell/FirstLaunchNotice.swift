import SwiftUI
import SymairaTheme

/// One-time, non-blocking explanation of what a bundle-ID change actually
/// changed. The text is built from the per-item migration results: a fresh
/// install has no results and no banner, and nothing is claimed as carried
/// over unless that item really copied or was kept.
enum FirstLaunchNotice {
    static let markerKey = "symaira.firstLaunch.notice.v1"
    /// A `Bool`; set by dismiss, cleared when a later launch has new evidence.
    static let dismissedKey = "symaira.firstLaunch.notice.dismissed"
    /// The per-item lines recorded at the launch that had migrations.
    static let linesKey = "symaira.firstLaunch.notice.lines"

    /// What the startup migrations actually did. Deliberately item-by-item:
    /// documents were never copied and are never claimed here.
    struct MigrationSummary: Equatable, Sendable {
        var defaultsCopied: [String] = []
        var defaultsKept: [String] = []
        var brainCopied: [String] = []
        var brainKept: [String] = []
        var dictationCopied: [String] = []
        var dictationKept: [String] = []
        var tokenCopied = false
        var tokenKeptExisting = false
        var tokenNeedsReentry = false
        var tokenDenied = false
        /// True only when the failure happened after an old token/prompt was
        /// found. A transient read error on a fresh install is not an upgrade.
        var tokenUpgradeEvidence = false
        /// Passed in from the migration so the string stays in one place.
        var tokenReentryHint = ""

        var hasUpgradeEvidence: Bool {
            !defaultsCopied.isEmpty || !defaultsKept.isEmpty
                || !brainCopied.isEmpty || !brainKept.isEmpty
                || !dictationCopied.isEmpty || !dictationKept.isEmpty
                || tokenCopied || tokenKeptExisting
                || ((tokenNeedsReentry || tokenDenied) && tokenUpgradeEvidence)
        }
    }

    /// Local copy of the hint: this file is on the Agents side of the
    /// boundary and must not import `SymDeskCore`.
    static let defaultReentryHint = "The server token was not carried over. "
        + "Enter it again in Connect server so Symaira can reach your server."

    /// Facts that hold on every upgrade, regardless of what was migrated.
    static let lines = [
        "macOS permissions (microphone, screen recording, accessibility), vault folder bookmarks, Shortcuts and login items belong to the old app ID: you may be asked to allow them again the next time you use those features.",
    ]

    static func lines(for summary: MigrationSummary) -> [String] {
        var result: [String] = []
        if !summary.defaultsCopied.isEmpty {
            result.append("Previous Desktop settings were copied: \(summary.defaultsCopied.count) key(s).")
        }
        if !summary.defaultsKept.isEmpty {
            result.append("Settings already set in Symaira were kept: \(summary.defaultsKept.count) key(s).")
        }
        if !summary.brainCopied.isEmpty {
            result.append("Former Brain settings were copied: \(summary.brainCopied.count) key(s).")
        }
        if !summary.brainKept.isEmpty {
            result.append("Brain settings already set in Symaira were kept: \(summary.brainKept.count) key(s).")
        }
        if !summary.dictationCopied.isEmpty {
            result.append("Dictation preferences were copied: \(summary.dictationCopied.count) key(s).")
        }
        if !summary.dictationKept.isEmpty {
            result.append("Dictation preferences already set in Symaira were kept: \(summary.dictationKept.count) key(s).")
        }
        if summary.tokenCopied {
            result.append("The server token was copied from the previous app.")
        } else if summary.tokenKeptExisting {
            result.append("The server token already in Symaira was kept.")
        } else if summary.tokenNeedsReentry {
            result.append(summary.tokenReentryHint.isEmpty
                ? Self.defaultReentryHint : summary.tokenReentryHint)
            if summary.tokenDenied {
                result.append("The keychain prompt was dismissed; it will be offered again on a later launch.")
            }
        }
        result.append(contentsOf: lines)
        return result
    }

    static func pendingLines(in defaults: UserDefaults = .standard) -> [String]? {
        guard let lines = defaults.stringArray(forKey: linesKey), !lines.isEmpty else { return nil }
        return lines
    }

    static func shouldShow(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: markerKey)
            && !defaults.bool(forKey: dismissedKey)
            && pendingLines(in: defaults) != nil
    }

    /// Called once at startup. A fresh install records no lines and therefore
    /// never shows the upgrade notice.
    static func markLaunched(
        in defaults: UserDefaults = .standard,
        summary: MigrationSummary = MigrationSummary()
    ) {
        defaults.set(true, forKey: markerKey)
        let lines = Self.lines(for: summary)
        if summary.hasUpgradeEvidence {
            defaults.set(lines, forKey: linesKey)
            // New information on a later launch reopens a previously
            // dismissed notice (N2). The dismissal is not permanent when a
            // new denial arrives.
            defaults.set(false, forKey: dismissedKey)
        }
        // With no new evidence, leave an existing undismissed notice alone.
        // A fresh install has no lines at all, so it still shows nothing.
    }

    static func dismiss(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: dismissedKey)
        defaults.removeObject(forKey: linesKey)
    }
}

@MainActor
final class FirstLaunchNoticeModel: ObservableObject {
    static let shared = FirstLaunchNoticeModel()

    @Published private(set) var lines: [String]?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lines = FirstLaunchNotice.pendingLines(in: defaults)
    }

    func dismiss() {
        FirstLaunchNotice.dismiss(in: defaults)
        lines = nil
    }
}

struct FirstLaunchNoticeBanner: View {
    @ObservedObject var model: FirstLaunchNoticeModel = .shared

    var body: some View {
        if let lines = model.lines {
            SymairaNotice(
                title: "Welcome to Symaira",
                message: lines.joined(separator: "\n"),
                tone: .informative,
                onDismiss: { model.dismiss() }
            )
            .padding(.horizontal, SymairaSpacing.xLarge)
            .padding(.top, SymairaSpacing.small)
            .frame(maxWidth: 720)
        }
    }
}
