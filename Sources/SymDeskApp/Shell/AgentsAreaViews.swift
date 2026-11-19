import SwiftUI
import SymairaTheme

/// Sidebar while the Workspace cannot show anything yet (no vault, core not
/// ready) but the switcher is visible: only the switcher, so the user can
/// move to Agents from the onboarding or the core state.
struct AreaOnlySidebarView: View {
    let areaSwitcher: AreaSwitcher?
    let showsLabels: Bool

    var body: some View {
        VStack(alignment: showsLabels ? .leading : .center, spacing: SymairaSpacing.large) {
            areaSwitcher
            Spacer(minLength: 0)
        }
        .padding(SymairaSpacing.medium)
        .frame(maxHeight: .infinity)
    }
}
