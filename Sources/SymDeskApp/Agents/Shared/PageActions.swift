import SwiftUI

/// A page action that the app menu can trigger while the page is visible.
///
/// Pages publish their refresh and their single primary action through
/// focused scene values, so ⌘R and ⌘N act on the page in front without the
/// menu knowing any page type. Both hosts use these helpers: the Desktop app
/// merges the two actions into its command group (`AreaCommands`), the Brain
/// app into its `PageCommands`.
struct PageAction: Equatable {
    let title: String
    let isEnabled: Bool
    let perform: () -> Void

    init(_ title: String, isEnabled: Bool = true, perform: @escaping () -> Void) {
        self.title = title
        self.isEnabled = isEnabled
        self.perform = perform
    }

    /// By title and state only: a page builds a new closure on every
    /// evaluation, and a focused value that always differs re-evaluates the
    /// `App` body in a loop (see `FocusedSelection`). `perform` must act
    /// through state or reference types, never on a captured snapshot.
    static func == (lhs: PageAction, rhs: PageAction) -> Bool {
        lhs.title == rhs.title && lhs.isEnabled == rhs.isEnabled
    }
}

private struct RefreshActionKey: FocusedValueKey {
    typealias Value = PageAction
}

private struct PrimaryActionKey: FocusedValueKey {
    typealias Value = PageAction
}

extension FocusedValues {
    var refreshAction: PageAction? {
        get { self[RefreshActionKey.self] }
        set { self[RefreshActionKey.self] = newValue }
    }

    var primaryAction: PageAction? {
        get { self[PrimaryActionKey.self] }
        set { self[PrimaryActionKey.self] = newValue }
    }
}

extension View {
    /// Publishes the page's refresh for ⌘R.
    func pageRefresh(_ perform: @escaping () -> Void) -> some View {
        focusedSceneValue(\.refreshAction, PageAction("Refresh", perform: perform))
    }

    /// Publishes the page's primary action for ⌘N. Pass `nil` when the page
    /// currently has no primary action, so the menu item falls back or disables itself.
    func pagePrimaryAction(_ action: PageAction?) -> some View {
        focusedSceneValue(\.primaryAction, action)
    }
}
