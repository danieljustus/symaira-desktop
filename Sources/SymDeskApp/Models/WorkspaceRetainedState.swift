import SwiftUI

/// Values that Workspace pages keep while another area is shown.
///
/// Switching areas unmounts the Workspace content (it is deliberately not kept
/// alive behind the Agents area: its key shortcuts and timers would stay
/// live), so `@State` inside a page is lost. The few values worth keeping (the
/// document search and filters, the graph view, the notebook selection) use
/// `@RetainedState`, which stores them here, in the window's
/// `ContentViewModel`, instead. Values are per window and per vault: a vault
/// switch resets them.
///
/// Not retained: scroll positions, and the Meetings page (its model belongs to
/// the recording flow, `UI/MeetingsView.swift`).
final class WorkspaceRetainedState: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    func value<Value>(_ key: String, as type: Value.Type = Value.self) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return values[key] as? Value
    }

    func set<Value>(_ value: Value, for key: String) {
        lock.lock()
        values[key] = value
        lock.unlock()
    }

    func reset() {
        lock.lock()
        values = [:]
        lock.unlock()
    }

    var keys: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values.keys.sorted()
    }
}

private struct WorkspaceRetainedStateKey: EnvironmentKey {
    static let defaultValue: WorkspaceRetainedState? = nil
}

extension EnvironmentValues {
    /// The store of the window's Workspace; nil outside the main window
    /// (previews, tests), where `@RetainedState` behaves like `@State`.
    var workspaceRetainedState: WorkspaceRetainedState? {
        get { self[WorkspaceRetainedStateKey.self] }
        set { self[WorkspaceRetainedStateKey.self] = newValue }
    }
}

/// `@State` that survives the page being unmounted: the value lives in the
/// window's `WorkspaceRetainedState` under `key`. Without a store in the
/// environment it is plain local state.
@propertyWrapper
struct RetainedState<Value>: DynamicProperty {
    @Environment(\.workspaceRetainedState) private var store
    @State private var local: Value
    /// Bumped on every write so the owning view re-renders (the store is not observed).
    @State private var revision = 0
    private let key: String

    init(wrappedValue: Value, _ key: String) {
        _local = State(initialValue: wrappedValue)
        self.key = key
    }

    var wrappedValue: Value {
        get { store?.value(key, as: Value.self) ?? local }
        nonmutating set {
            if let store {
                store.set(newValue, for: key)
            } else {
                local = newValue
            }
            revision &+= 1
        }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}
