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
//   count only when the review count showed it. A job that takes over a shown count clears the
//   count first (re-review I-1); a job that ends restores the count if one is set.
// - `DockBadgeArbiter` is the only writer of the badge. It keeps the last content it wrote, so an
//   unchanged content writes nothing, and it writes the review count once at the first report of
//   the review queue, zero included (re-review I-2). The idle emission at launch writes nothing
//   before that report, so a count left by an earlier launch survives until the queue is read.
// - `DockBadgeCountChannel` delivers the count writes to the notification center one at a time
//   and in the order they were sent (re-review M-2).

/// What the badge shows. `unknown` is the state before the arbiter has written anything.
enum DockBadgeContent: Equatable {
    case unknown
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

    var isReviewCount: Bool {
        if case .reviewCount = self { return true }
        return false
    }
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
        // Nothing shown yet means nothing to clear. The first write of the count is the arbiter's
        // rule (`DockBadgeArbiter.refresh`), not this policy's.
        let previous: DockBadgeContent = shown == .unknown ? .empty : shown
        guard previous != desired else { return [] }
        switch desired {
        case .unknown:
            return []
        case .review(let count):
            // The job's label is ours to clear; the count replaces whatever else is shown.
            if case .job = previous { return [.label(nil), .reviewCount(count)] }
            return [.reviewCount(count)]
        case .job(let label):
            // A count shown until now is ours to clear before the label takes the badge (I-1).
            if case .review = previous { return [.reviewCount(0), .label(label)] }
            return [.label(label)]
        case .empty:
            if case .job = previous { return [.label(nil)] }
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

    /// The last review count requested (0 = none). Meaningful once `countReported`.
    private var reviewCount = 0
    /// True once the review queue has reported a count, zero included.
    private var countReported = false
    /// True once the count has been written. The first report is always written (re-review I-2).
    private var countWritten = false
    /// The label the running job wants now, `nil` when none.
    private var jobLabel: String?
    /// What the badge shows, as last written. `.unknown` until the first write.
    private var shown: DockBadgeContent = .unknown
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
        countReported = true
        refresh()
    }

    /// The label the running job wants, or `nil` when it wants none.
    func setJobLabel(_ label: String?) {
        jobLabel = label
        refresh()
    }

    private func refresh() {
        let desired = DockBadgePolicy.desired(reviewCount: reviewCount, jobLabel: jobLabel)
        var writes = DockBadgePolicy.writes(from: shown, to: desired)
        // The first report of the count is written even when the policy has nothing to change
        // (a zero over a job, or a zero over nothing): a count the notification center kept from an
        // earlier launch must not survive the report. Before a report, a job alone never writes it.
        if countReported, !countWritten, !writes.contains(where: \.isReviewCount) {
            writes.append(.reviewCount(reviewCount))
        }
        for write in writes {
            switch write {
            case .label(let label):
                labelWriter(label)
            case .reviewCount(let count):
                // Only a write that reaches the writer counts as written (re-review MIN-5).
                if let countWriter {
                    countWriter(count)
                    countWritten = true
                }
            }
        }
        shown = desired
    }
}

/// Delivers review-count writes to the notification center in the order they were sent. Each
/// write is awaited before the next one starts, so the center ends on the arbiter's last value.
/// (One unstructured Task per write, as before, could finish out of order: re-review M-2.)
/// The stream is never finished: the channel lives as long as its owner, one per process.
@MainActor
final class DockBadgeCountChannel {
    private let continuation: AsyncStream<Int>.Continuation

    init(write: @escaping @MainActor (Int) async -> Void) {
        let (stream, continuation) = AsyncStream<Int>.makeStream()
        self.continuation = continuation
        Task {
            for await value in stream {
                await write(value)
            }
        }
    }

    func send(_ value: Int) {
        continuation.yield(value)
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
