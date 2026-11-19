import AppKit
import SwiftUI
import SymairaTheme

/// The separate Meet agent app, which recording and dictation replaced. Only looked up, never
/// launched, quit or removed: the user does that.
enum LegacyAgent {
    static let bundleID = "dev.symaira.symmeet.agent"
    static let displayName = "Symaira Meet"
    /// `Bool`: the user dismissed the "still installed" notice.
    static let noticeDismissedKey = "legacyAgent.noticeDismissed"

    enum Notice: Equatable {
        /// The old app is on this Mac.
        case installed
        /// The old app is running: two apps now compete for the dictation key.
        case running
    }

    /// Which notice to show. A running agent is a live conflict and is shown again even after
    /// the "installed" notice was dismissed.
    static func notice(installed: Bool, running: Bool, dismissed: Bool) -> Notice? {
        if running { return .running }
        if installed, !dismissed { return .installed }
        return nil
    }

    static func title(for notice: Notice) -> String {
        switch notice {
        case .installed: "\(displayName) Is Still Installed"
        case .running: "\(displayName) Is Running"
        }
    }

    static func message(for notice: Notice) -> String {
        let moved =
            "Recording and dictation are now part of Symaira Desktop. "
            + "Quit and remove \(displayName) so two apps do not compete for the dictation key."
        let permissions =
            " Permissions must be granted again to Symaira Desktop: Microphone, Screen Recording and Accessibility."
        let untouched = " Nothing was changed or deleted."
        switch notice {
        case .installed: return moved + permissions + untouched
        case .running: return "\(displayName) is running right now. " + moved + permissions + untouched
        }
    }

    /// The facts about the old app, injected so the decision is testable.
    struct Facts: Equatable {
        var installedURL: URL?
        var running: Bool
    }

    /// Looks the app up by bundle id through Launch Services and the running-application list.
    @MainActor
    static func currentFacts(
        lookupURL: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        isRunning: (String) -> Bool = { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id).contains {
                !$0.isTerminated
            }
        }
    ) -> Facts {
        Facts(installedURL: lookupURL(bundleID), running: isRunning(bundleID))
    }

    static func notice(facts: Facts, dismissed: Bool) -> Notice? {
        notice(
            installed: facts.installedURL != nil || facts.running, running: facts.running,
            dismissed: dismissed)
    }

    /// Privacy panes the user has to visit again for the new app identity.
    enum PrivacyPane: String, CaseIterable {
        case microphone = "Privacy_Microphone"
        case screenRecording = "Privacy_ScreenCapture"
        case accessibility = "Privacy_Accessibility"

        var title: String {
            switch self {
            case .microphone: "Microphone"
            case .screenRecording: "Screen Recording"
            case .accessibility: "Accessibility"
            }
        }

        var url: URL? {
            URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")
        }
    }
}

/// Inline notice shown in Settings and on the Meetings screen while the old agent is around.
struct LegacyAgentNoticeView: View {
    /// Pads the notice like the other lane notices on the Meetings screen. The padding is
    /// part of the notice, so nothing is left behind when there is none.
    var inset = false
    @AppStorage(LegacyAgent.noticeDismissedKey) private var dismissed = false
    @State private var facts = LegacyAgent.Facts(installedURL: nil, running: false)

    var body: some View {
        Group {
            if let notice = LegacyAgent.notice(facts: facts, dismissed: dismissed) {
                VStack(alignment: .leading, spacing: SymairaSpacing.small) {
                    SymairaNotice(
                        title: LegacyAgent.title(for: notice),
                        message: LegacyAgent.message(for: notice),
                        tone: notice == .running ? .warning : .informative,
                        onDismiss: notice == .installed ? { dismissed = true } : nil)
                    HStack(spacing: SymairaSpacing.small) {
                        // Known CoreKit gap: no shared menu-button component; a bare Menu in button style.
                        Menu("Open Privacy Settings") {
                            ForEach(LegacyAgent.PrivacyPane.allCases, id: \.self) { pane in
                                Button(pane.title) {
                                    if let url = pane.url { NSWorkspace.shared.open(url) }
                                }
                            }
                        }
                        .menuStyle(.button)
                        .fixedSize()
                        if let url = facts.installedURL {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                            .symairaButtonStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, inset ? SymairaSpacing.large : 0)
                .padding(.bottom, inset ? SymairaSpacing.large : 0)
                .accessibilityElement(children: .contain)
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
            _ in refresh()
        }
    }

    private func refresh() {
        facts = LegacyAgent.currentFacts()
    }
}
