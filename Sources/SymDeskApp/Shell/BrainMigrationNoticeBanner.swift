import SwiftUI
import SymairaTheme

/// The notice the one-time Brain settings migration leaves behind: what was
/// copied, what was not and why, and that sync starts in Dry Run. Shown once at
/// the top of the main window until it is dismissed; it never blocks anything.
/// One model is shared by all windows, so dismissing it in one closes it in all.
@MainActor
final class BrainMigrationNoticeModel: ObservableObject {
    static let shared = BrainMigrationNoticeModel()

    @Published private(set) var lines: [String]?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lines = BrainSettingsMigration.pendingNotice(in: defaults)
    }

    func dismiss() {
        BrainSettingsMigration.dismissNotice(in: defaults)
        lines = nil
    }
}

struct BrainMigrationNoticeBanner: View {
    @ObservedObject var model: BrainMigrationNoticeModel = .shared

    var body: some View {
        if let lines = model.lines {
            SymairaNotice(
                title: "Settings Copied from Symaira Brain",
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
