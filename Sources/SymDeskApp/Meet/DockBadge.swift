import AppKit
import Combine
import Foundation

// One owner for the Dock icon's badge. Two features write it: the review count
// (`NotificationManager`, through `UNUserNotificationCenter.setBadgeCount`) and a running
// transcription job (`ProcessingIndicator`, through `NSApplication.dockTile.badgeLabel`). On macOS
// both are the same badge, so each writer overwrote the other (re-review N-2).
//
// Product decision (docs/meet-recording-screens.md, "Dock badge owner"): the review count has
// priority. The job's label is shown only while no review count is set.
//
// - `DockBadgePolicy` decides what the badge should show and which writes move it there. It
//   clears only what it showed itself: a job's label only when the job showed it, and a review
//   count only when the review count showed it.
// - `DockBadgeArbiter` is the only writer of the badge. It keeps the last content it wrote, so an
//   unchanged content writes nothing: the idle emission at launch and after every job cannot wipe
//   a review count, and a refresh with the same count does not rewrite it.

/// What the badge shows.
enum DockBadgeContent: Equatable {
    case empty
    case review(Int)
    case job(String)
}

/// One write to the two channels of the badge.
enum DockBadgeWrite: Equatable {
    /// `dockTile.badgeLabel`; `nil` clears the label.
    case label(String?)
    /// The review count through the notification center; `0` clears it.
    case reviewCount(Int)
}

enum DockBadgePolicy {
    /// The review count (0 = none set) wins; the job label shows only without one.
    static func desired(reviewCount: Int, jobLabel: String?) -> DockBadgeContent {
        if reviewCount > 0 { return .review(reviewCount) }
        if let jobLabel { return .job(jobLabel) }
        return .empty
    }

    /// The writes that move the badge from `shown` to `desired`. Nothing is written when the
    /// content is unchanged.
    static func writes(from shown: DockBadgeContent, to desired: DockBadgeContent) -> [DockBadgeWrite] {
        guard shown != desired else { return [] }
        switch desired {
        case .review(let count):
            // The job's label is ours to clear; the count replaces whatever else is shown.
            if case .job = shown { return [.label(nil), .reviewCount(count)] }
            return [.reviewCount(count)]
        case .job(let label):
            return [.label(label)]
        case .empty:
            if case .job = shown { return [.label(nil)] }
            return [.reviewCount(0)]
        }
    }

    /// The label the running job wants: its percent (or "…" while unknown) unless the menu bar
    /// item exists, which already shows the job (`ProcessingIndicator`). Re-evaluated whenever the
    /// activity or one of the inputs of the menu bar item changes.
    static func jobLabel(
        activity: MeetingProcessor.Activity, recordingActive: Bool, menuBarEnabled: Bool,
        dictationEnabled: Bool
    ) -> String? {
        let present = LifecyclePolicy.menuBarItemInserted(
            recordingActive: recordingActive, menuBarEnabled: menuBarEnabled,
            dictationEnabled: dictationEnabled)
        return ProcessingIndicator.dockBadge(for: activity, menuBarItemPresent: present)
    }
}

/// The only writer of the Dock badge.
@MainActor
final class DockBadgeArbiter {
    static let shared = DockBadgeArbiter()

    /// The last review count requested (0 = none).
    private var reviewCount = 0
    /// The label the running job wants now, `nil` when none.
    private var jobLabel: String?
    /// What the badge shows, as last written.
    private var shown: DockBadgeContent = .empty
    private let labelWriter: (String?) -> Void
    /// Writes the review count; set by `NotificationManager`, which owns the notification center.
    var countWriter: (@MainActor (Int) -> Void)?

    init(
        labelWriter: @escaping (String?) -> Void = {
            NSApplication.shared.dockTile.badgeLabel = $0
        }
    ) {
        self.labelWriter = labelWriter
    }

    /// The review count the notification logic wants (0 clears it).
    func setReviewCount(_ count: Int) {
        reviewCount = max(0, count)
        refresh()
    }

    /// The label the running job wants, or `nil` when it wants none.
    func setJobLabel(_ label: String?) {
        jobLabel = label
        refresh()
    }

    private func refresh() {
        let desired = DockBadgePolicy.desired(reviewCount: reviewCount, jobLabel: jobLabel)
        for write in DockBadgePolicy.writes(from: shown, to: desired) {
            switch write {
            case .label(let label):
                labelWriter(label)
            case .reviewCount(let count):
                countWriter?(count)
            }
        }
        shown = desired
    }
}

/// Feeds the arbiter with the job's label and re-evaluates it whenever one of its inputs changes:
/// the activity, the recorder's active state and the two preferences that put the menu bar item
/// there. The publishers are injected so tests drive it with subjects.
@MainActor
final class DockBadgeFeed {
    private var activity: MeetingProcessor.Activity = .idle
    private var recordingActive = false
    private let menuBarEnabled: () -> Bool
    private let dictationEnabled: () -> Bool
    private let arbiter: DockBadgeArbiter
    private var subscriptions: [AnyCancellable] = []

    init(
        activity: AnyPublisher<MeetingProcessor.Activity, Never>,
        recordingActive: AnyPublisher<Bool, Never>,
        preferencesChanged: AnyPublisher<Void, Never>,
        menuBarEnabled: @escaping () -> Bool,
        dictationEnabled: @escaping () -> Bool,
        arbiter: DockBadgeArbiter
    ) {
        self.menuBarEnabled = menuBarEnabled
        self.dictationEnabled = dictationEnabled
        self.arbiter = arbiter
        // The publishers deliver on the main actor. Each sink takes its new value from the
        // emission, because the published property is stored only after its sinks run.
        subscriptions = [
            activity.sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.activity = value
                    self?.evaluate()
                }
            },
            recordingActive.removeDuplicates().sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.recordingActive = value
                    self?.evaluate()
                }
            },
            preferencesChanged.sink { [weak self] in
                MainActor.assumeIsolated { self?.evaluate() }
            },
        ]
    }

    private func evaluate() {
        arbiter.setJobLabel(
            DockBadgePolicy.jobLabel(
                activity: activity, recordingActive: recordingActive,
                menuBarEnabled: menuBarEnabled(), dictationEnabled: dictationEnabled()))
    }
}
