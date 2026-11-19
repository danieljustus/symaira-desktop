import SwiftUI

private struct DestinationKey: FocusedValueKey {
    typealias Value = Binding<Destination>
}

extension FocusedValues {
    var brainDestination: Binding<Destination>? {
        get { self[DestinationKey.self] }
        set { self[DestinationKey.self] = newValue }
    }
}

/// Menu commands for the page in front: refresh and its primary action.
///
/// ⌘N belongs to the page's primary action (New Profile, New Memory, …), so
/// the default New Window item is replaced and moves to ⌘⇧N.
struct PageCommands: Commands {
    static let windowID = "main"

    @FocusedValue(\.refreshAction) private var refresh
    @FocusedValue(\.primaryAction) private var primary
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(primary?.title ?? "New Item") { primary?.perform() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(primary == nil || primary?.isEnabled == false)
            Button("New Window") { openWindow(id: Self.windowID) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(after: .toolbar) {
            Button("Refresh") { refresh?.perform() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(refresh == nil)
        }
    }
}
