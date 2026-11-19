import SwiftUI
import SymairaTheme

/// The area switcher at the top of the sidebar (navigation draft 4.1): one
/// `SymairaNavigationButton` per visible area; the collapsed rail shows the
/// icons only. The button already carries the title as its accessibility
/// label and the selected trait.
struct AreaSwitcher: View {
    let areas: [DeskArea]
    @Binding var selection: DeskArea
    let showsLabels: Bool

    static func accessibilityIdentifier(for area: DeskArea) -> String {
        "symdesk-area-\(area.id)"
    }

    var body: some View {
        VStack(spacing: SymairaSpacing.xSmall) {
            ForEach(Array(areas.enumerated()), id: \.element) { index, area in
                SymairaNavigationButton(
                    area.title, icon: area.icon, isSelected: selection == area, showsLabel: showsLabels
                ) {
                    selection = area
                }
                .accessibilityIdentifier(Self.accessibilityIdentifier(for: area))
                .help("Show \(area.title) (⌥⌘\(index + 1))")
            }
        }
        .padding(3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Areas")
    }
}

/// The front window's area selection, for `AreaCommands`.
struct AreaNavigation {
    let visibleAreas: [DeskArea]
    let selection: Binding<DeskArea>
}

private struct AreaNavigationKey: FocusedValueKey {
    typealias Value = AreaNavigation
}

extension FocusedValues {
    var areaNavigation: AreaNavigation? {
        get { self[AreaNavigationKey.self] }
        set { self[AreaNavigationKey.self] = newValue }
    }
}

/// The one command group of the area shell: View ▸ Show Workspace (⌥⌘1) and
/// Show Agents (⌥⌘2, only while the area is visible). Digits ⌘1 to ⌘7 stay
/// with `SymairaCommands`, which the Workspace feeds with its destinations.
struct AreaCommands: Commands {
    @FocusedValue(\.areaNavigation) private var navigation

    struct Entry: Equatable {
        let area: DeskArea
        let title: String
        let digit: Character
    }

    static func entries(visibleAreas: [DeskArea]) -> [Entry] {
        visibleAreas.enumerated().map { index, area in
            Entry(area: area, title: "Show \(area.title)", digit: Character("\(index + 1)"))
        }
    }

    /// ⌘1 to ⌘7 act on the selected area's destination list; only the
    /// Workspace has one today.
    static func destinationCommandsAvailable(in area: DeskArea) -> Bool { area == .workspace }

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            if let navigation, AreaVisibility.showsSwitcher(navigation.visibleAreas) {
                Divider()
                ForEach(Self.entries(visibleAreas: navigation.visibleAreas), id: \.area) { entry in
                    Button(entry.title) { navigation.selection.wrappedValue = entry.area }
                        .keyboardShortcut(KeyEquivalent(entry.digit), modifiers: [.command, .option])
                }
            }
        }
    }
}
