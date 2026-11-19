import SwiftUI
import SymairaTheme

/// The Overview page's use of the topography state.
///
/// The window has one topography model shared by every page behind it (the
/// Workspace dashboard never sets it). The Overview sets it from its loading
/// state while it is shown and must hand it back as `.idle` when it goes away
/// (page change, area switch, the unreachable state replacing it), or the
/// Workspace dashboard keeps the "thinking" or "problem" look of a page that
/// is no longer there (A2.3 review I2).
enum OverviewTopography {
    static func state(
        isLoading: Bool, isInitializing: Bool, hasError: Bool, needsInitialization: Bool
    ) -> SymairaTopoState {
        if isLoading || isInitializing { return .thinking }
        if hasError { return .problem }
        if needsInitialization { return .input }
        return .idle
    }

    /// Called when the Overview, or the unreachable state in its place, appears
    /// or disappears: nothing of Agents stays set on the shared model.
    @MainActor
    static func release(_ model: SymairaTopoModel?) {
        model?.state = .idle
    }
}
