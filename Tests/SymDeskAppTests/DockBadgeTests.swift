import Combine
import XCTest

@testable import SymDesk

/// The Dock icon has one badge and two writers: the review count (`NotificationManager`) and the
/// running transcription job (`ProcessingIndicator`). `DockBadgeArbiter` is the only writer
/// (re-review N-2). The policy is pure; the arbiter and the feed are tested with fake writers
/// and subjects (no Dock, no `UNUserNotificationCenter`, no job).
@MainActor
final class DockBadgeTests: XCTestCase {
    /// Records every write of both channels, in order.
    private final class Writes {
        var labels: [String?] = []
        var counts: [Int] = []
    }

    private func arbiter() -> (DockBadgeArbiter, Writes) {
        let writes = Writes()
        let arbiter = DockBadgeArbiter(labelWriter: { writes.labels.append($0) })
        arbiter.countWriter = { writes.counts.append($0) }
        return (arbiter, writes)
    }

    // MARK: Pure policy

    func testTheReviewCountHasPriorityOverTheJob() {
        XCTAssertEqual(DockBadgePolicy.desired(reviewCount: 2, jobLabel: "42 %"), .review(2))
    }

    func testTheJobShowsOnlyWhileNoReviewCountIsSet() {
        XCTAssertEqual(DockBadgePolicy.desired(reviewCount: 0, jobLabel: "42 %"), .job("42 %"))
        XCTAssertEqual(DockBadgePolicy.desired(reviewCount: 0, jobLabel: nil), .empty)
    }

    func testTheWritesTouchOnlyWhatTheBadgeShowed() {
        // A job that ends clears its own label; a review count that ends clears only the count.
        XCTAssertEqual(DockBadgePolicy.writes(from: .job("42 %"), to: .empty), [.label(nil)])
        XCTAssertEqual(DockBadgePolicy.writes(from: .review(3), to: .empty), [.reviewCount(0)])
        // A job ending over a remembered count restores the count and clears the label.
        XCTAssertEqual(
            DockBadgePolicy.writes(from: .job("42 %"), to: .review(3)),
            [.label(nil), .reviewCount(3)])
        // Nothing shown, nothing to clear: idle writes nothing.
        XCTAssertEqual(DockBadgePolicy.writes(from: .empty, to: .empty), [])
        XCTAssertEqual(DockBadgePolicy.writes(from: .review(3), to: .review(3)), [])
    }

    func testTheMenuBarItemTakesTheJobLabelAway() {
        XCTAssertNil(
            DockBadgePolicy.jobLabel(
                activity: .running(UUID(), .transcribing, fraction: 0.4),
                recordingActive: false, menuBarEnabled: true, dictationEnabled: false))
        XCTAssertEqual(
            DockBadgePolicy.jobLabel(
                activity: .running(UUID(), .transcribing, fraction: 0.4),
                recordingActive: false, menuBarEnabled: false, dictationEnabled: false),
            "40 %")
    }

    // MARK: Arbiter

    /// The idle emission at launch and after every job must never wipe a review count.
    func testIdleNeverWipesAReviewCount() {
        let (arbiter, writes) = arbiter()
        arbiter.setJobLabel(nil)
        XCTAssertEqual(writes.labels, [])
        XCTAssertEqual(writes.counts, [])

        arbiter.setReviewCount(4)
        arbiter.setJobLabel(nil)
        arbiter.setJobLabel(nil)
        XCTAssertEqual(writes.counts, [4])
        XCTAssertEqual(writes.labels, [])
    }

    func testAReviewCountIsWrittenWithoutAJob() {
        let (arbiter, writes) = arbiter()
        arbiter.setReviewCount(3)
        arbiter.setReviewCount(3)  // a refresh with the same count writes nothing
        arbiter.setReviewCount(0)
        XCTAssertEqual(writes.counts, [3, 0])
        XCTAssertEqual(writes.labels, [])
    }

    func testAJobDoesNotOverwriteAReviewCount() {
        let (arbiter, writes) = arbiter()
        arbiter.setReviewCount(3)
        arbiter.setJobLabel("42 %")
        arbiter.setJobLabel("77 %")
        arbiter.setJobLabel(nil)
        XCTAssertEqual(writes.counts, [3], "the count is written once and never replaced")
        XCTAssertEqual(writes.labels, [], "the job's label never reaches the badge")
    }

    func testAJobShowsWhileNoReviewCountIsSetAndItsLabelIsNotRewritten() {
        let (arbiter, writes) = arbiter()
        arbiter.setJobLabel("…")
        arbiter.setJobLabel("…")
        arbiter.setJobLabel("42 %")
        arbiter.setJobLabel(nil)
        XCTAssertEqual(writes.labels, ["…", "42 %", nil])
        XCTAssertEqual(writes.counts, [])
    }

    /// A review count that arrives while a job is shown takes the badge (review has priority),
    /// and when the job ends the count is still there and nothing else is written.
    func testAReviewCountArrivingDuringAJobTakesTheBadgeAndSurvivesTheJobEnd() {
        let (arbiter, writes) = arbiter()
        arbiter.setJobLabel("42 %")
        arbiter.setReviewCount(2)
        arbiter.setJobLabel(nil)
        XCTAssertEqual(writes.labels, ["42 %", nil])
        XCTAssertEqual(writes.counts, [2])
    }

    /// Re-review I-1: a job that takes over a shown review count clears the count it wrote.
    func testAJobTakingOverAShownReviewCountClearsTheCount() {
        XCTAssertEqual(
            DockBadgePolicy.writes(from: .review(3), to: .job("42 %")),
            [.reviewCount(0), .label("42 %")])
    }

    func testCountThenLabelThenEndWithoutCountLeavesNoCountBehind() {
        let (arbiter, writes) = arbiter()
        arbiter.setReviewCount(3)
        arbiter.setJobLabel("42 %")
        arbiter.setReviewCount(0)
        arbiter.setJobLabel(nil)
        XCTAssertEqual(writes.counts, [3, 0])
        XCTAssertEqual(writes.labels, ["42 %", nil])
    }

    func testCountThenLabelThenEndWithCountRestoresTheCount() {
        let (arbiter, writes) = arbiter()
        arbiter.setReviewCount(3)
        arbiter.setJobLabel("42 %")
        arbiter.setReviewCount(0)
        arbiter.setReviewCount(2)
        arbiter.setJobLabel(nil)
        XCTAssertEqual(writes.counts, [3, 0, 2], "the count set during the job is shown and kept")
        XCTAssertEqual(writes.labels, ["42 %", nil])
    }

    func testACountArrivingMidJobAfterAnEarlierCountWasClearedTakesTheBadge() {
        let (arbiter, writes) = arbiter()
        arbiter.setReviewCount(3)
        arbiter.setJobLabel("42 %")
        arbiter.setReviewCount(0)
        arbiter.setReviewCount(2)
        XCTAssertEqual(writes.counts, [3, 0, 2])
        XCTAssertEqual(writes.labels, ["42 %", nil], "the label is let go when the count takes the badge")
    }

    /// Re-review I-2: the first count the review queue reports is always written, zero included,
    /// so a count the notification center kept from an earlier launch is cleared at launch.
    func testAFreshArbiterWritesTheFirstZeroCount() {
        let (arbiter, writes) = arbiter()
        arbiter.setReviewCount(0)
        XCTAssertEqual(writes.counts, [0])
        arbiter.setReviewCount(0)
        XCTAssertEqual(writes.counts, [0], "a later zero is not rewritten")
    }

    /// Re-review I-2 with a job first: a job label that starts before the first count report must
    /// not swallow the first count write.
    func testTheFirstZeroCountIsWrittenEvenWhenAJobShowedFirst() {
        let (arbiter, writes) = arbiter()
        arbiter.setJobLabel("42 %")
        arbiter.setReviewCount(0)
        XCTAssertEqual(writes.counts, [0])
        XCTAssertEqual(writes.labels, ["42 %"])
    }

    // MARK: Ordered count writes (re-review M-2)

    @MainActor
    final class WriteLog {
        var values: [Int] = []
    }

    /// The first write is slow. With unstructured tasks the later writes finish first, so the
    /// center would end on a stale value; the channel must deliver them in the order sent.
    func testCountWritesReachTheCenterInTheOrderTheyWereSent() async {
        let log = WriteLog()
        let channel = DockBadgeCountChannel { value in
            if value == 3 { try? await Task.sleep(for: .milliseconds(40)) }
            log.values.append(value)
        }
        channel.send(3)
        channel.send(0)
        channel.send(5)
        var polls = 0
        while log.values.count < 3, polls < 2000 {
            polls += 1
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(log.values, [3, 0, 5])
    }

    /// Re-review MIN-5: a count that has no writer to send to has not been written. The first report
    /// must still reach the notification center once a writer is set.
    func testTheFirstCountIsNotCountedAsWrittenWithoutAWriter() {
        let writes = Writes()
        let arbiter = DockBadgeArbiter(labelWriter: { writes.labels.append($0) })
        arbiter.setReviewCount(0)  // no countWriter yet: nothing is sent
        arbiter.countWriter = { writes.counts.append($0) }
        arbiter.setReviewCount(0)
        XCTAssertEqual(writes.counts, [0], "the first zero reaches the center once a writer exists")
    }

    // MARK: Feed

    func testTheFeedFollowsTheJobAndTheMenuBarItem() {
        let writes = Writes()
        let arbiter = DockBadgeArbiter(labelWriter: { writes.labels.append($0) })
        let activity = PassthroughSubject<MeetingProcessor.Activity, Never>()
        let recording = CurrentValueSubject<Bool, Never>(false)
        let preferences = PassthroughSubject<Void, Never>()
        var menuBarEnabled = false
        let feed = DockBadgeFeed(
            activity: activity.eraseToAnyPublisher(),
            recordingActive: recording.eraseToAnyPublisher(),
            preferencesChanged: preferences.eraseToAnyPublisher(),
            menuBarEnabled: { menuBarEnabled },
            dictationEnabled: { false },
            arbiter: arbiter)
        withExtendedLifetime(feed) {
            let id = UUID()
            activity.send(.running(id, .transcribing, fraction: 0.42))
            XCTAssertEqual(writes.labels, ["42 %"])

            // The menu bar item appears (a preference change) while the job runs: its row shows
            // the job now, so the badge lets go of it.
            menuBarEnabled = true
            preferences.send()
            XCTAssertEqual(writes.labels, ["42 %", nil])

            // A recording starts and stops with the menu bar item still there: nothing changes.
            recording.send(true)
            recording.send(false)
            XCTAssertEqual(writes.labels, ["42 %", nil])

            menuBarEnabled = false
            preferences.send()
            XCTAssertEqual(writes.labels, ["42 %", nil, "42 %"])

            activity.send(.idle)
            XCTAssertEqual(writes.labels, ["42 %", nil, "42 %", nil])
        }
    }
}
