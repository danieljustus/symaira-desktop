import SwiftUI
import SymairaTheme

/// A one-time, non-blocking explanation of what a bundle-ID change cannot
/// carry over. Permissions, security-scoped vault bookmarks, Shortcuts and
/// login items belong to the old app identity; the user re-grants them here
/// when the affected feature is first used. The marker is set on first launch
/// and the notice is dismissed for good.
enum FirstLaunchNotice {
    static let markerKey = "symaira.firstLaunch.notice.v1"
    /// A `Bool`; once set the notice is not shown again.
    static let dismissedKey = "symaira.firstLaunch.notice.dismissed"

    static let lines = [
        "Symaira is the same app under a new identity. Your documents, settings and server token were carried over.",
        "macOS permissions (microphone, screen recording, accessibility), vault folder bookmarks, Shortcuts and login items belong to the old app ID: you may be asked to allow them again the next time you use those features.",
        "If a server token is missing on iPhone, enter it again in Connect server; iOS keychain items can stay tied to the old app ID.",
    ]

    static func shouldShow(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: markerKey) && !defaults.bool(forKey: dismissedKey)
    }

    static func markLaunched(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: markerKey)
    }

    static func dismiss(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: dismissedKey)
    }
}

@MainActor
final class FirstLaunchNoticeModel: ObservableObject {
    static let shared = FirstLaunchNoticeModel()

    @Published private(set) var isVisible: Bool
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isVisible = FirstLaunchNotice.shouldShow(in: defaults)
    }

    func dismiss() {
        FirstLaunchNotice.dismiss(in: defaults)
        isVisible = false
    }
}

struct FirstLaunchNoticeBanner: View {
    @ObservedObject var model: FirstLaunchNoticeModel = .shared

    var body: some View {
        if model.isVisible {
            SymairaNotice(
                title: "Welcome to Symaira",
                message: FirstLaunchNotice.lines.joined(separator: "\n"),
                tone: .informative,
                onDismiss: { model.dismiss() }
            )
            .padding(.horizontal, SymairaSpacing.xLarge)
            .padding(.top, SymairaSpacing.small)
            .frame(maxWidth: 720)
        }
    }
}
