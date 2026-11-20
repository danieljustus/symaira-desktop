import Foundation

extension LifecyclePolicy {
    /// What the `isInserted` setter of the menu bar item may write to the
    /// `menuBarEnabled` setting, or nil for "write nothing".
    ///
    /// SwiftUI calls the setter with `false` every time it reconciles an item
    /// that is not inserted, not only when the user removes it. Defence in
    /// depth against a write loop through this binding: a write, even of the
    /// value the setting already has, posts a defaults change that re-evaluates
    /// the `App` body. So the guard skips no-op writes and never writes while a
    /// capture or dictation keeps the item inserted. It is not the CPU fix: with
    /// only this guard in place the Debug app still spun at 88-97 %. The
    /// measured spin came from focused scene values that compared unequal on
    /// every evaluation (`docs/one-app/screens.md`, "CPU spin").
    static func menuBarSettingWrite(
        inserted: Bool, recordingActive: Bool, dictationEnabled: Bool, current: Bool
    ) -> Bool? {
        guard !inserted else { return nil }
        let next = menuBarEnabledAfterRemoval(
            recordingActive: recordingActive, dictationEnabled: dictationEnabled, current: current)
        return next == current ? nil : next
    }
}
