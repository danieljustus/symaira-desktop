import Foundation

extension LifecyclePolicy {
    /// What the `isInserted` setter of the menu bar item may write to the
    /// `menuBarEnabled` setting, or nil for "write nothing".
    ///
    /// SwiftUI calls the setter with `false` every time it reconciles an item
    /// that is not inserted, not only when the user removes it. Writing the
    /// setting (even with the value it already has) posts a defaults change,
    /// which re-evaluates the `App` body, which reconciles the item again: a
    /// loop that pins the main thread at 100 % with the default settings. So a
    /// write happens only when the setting really changes, and never while a
    /// capture or dictation keeps the item inserted.
    static func menuBarSettingWrite(
        inserted: Bool, recordingActive: Bool, dictationEnabled: Bool, current: Bool
    ) -> Bool? {
        guard !inserted else { return nil }
        let next = menuBarEnabledAfterRemoval(
            recordingActive: recordingActive, dictationEnabled: dictationEnabled, current: current)
        return next == current ? nil : next
    }
}
