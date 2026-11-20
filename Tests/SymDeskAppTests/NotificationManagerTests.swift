import Foundation
import XCTest
@testable import SymDesk
@testable import SymDeskCore
@preconcurrency import UserNotifications

@MainActor
private final class FakeNotificationCenter: NotificationCenterProviding {
    var requestedOptions: UNAuthorizationOptions?
    var requestResult: Bool = true
    var authStatus: UNAuthorizationStatus = .notDetermined
    var addedRequests: [UNNotificationRequest] = []
    var removedAll = false
    var badgeCount: Int?
    /// Every count the center received, in order (re-review M-C: "exactly one" and "zero first").
    private(set) var badgeWrites: [Int] = []
    var delegateInstalled = false

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        requestedOptions = options
        // The system answers a prompt once: the decided status is what the next read returns.
        authStatus = requestResult ? .authorized : .denied
        return requestResult
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        authStatus
    }

    func removeAllPendingNotificationRequests() {
        removedAll = true
    }

    func add(_ request: UNNotificationRequest) {
        addedRequests.append(request)
    }

    func setBadgeCount(_ newBadgeCount: Int) async throws {
        badgeCount = newBadgeCount
        badgeWrites.append(newBadgeCount)
    }

    func setDelegate(_ delegate: any UNUserNotificationCenterDelegate) {
        delegateInstalled = true
    }
}

/// The review queue the launch refresh reads. No vault, no `DeskCore`.
@MainActor
private final class FakeReviewQueue: ReviewQueueSource {
    var reviewCount = 0
    var documents: [DocumentItem] = []
    /// Set to make the read fail (no vault during onboarding, or a read error).
    var shouldThrow = false
    /// Every read, so a test can count the refreshes it caused (re-review M-C).
    private(set) var reads = 0

    func notificationQueue() async throws -> ReviewQueueSnapshot {
        reads += 1
        if shouldThrow { throw QueueBoom() }
        return ReviewQueueSnapshot(documents: documents, reviewCount: reviewCount)
    }
}

private struct QueueBoom: Error {}

@MainActor
private final class LabelLog {
    var values: [String?] = []
}

@MainActor
final class NotificationManagerTests: XCTestCase {
    /// A manager on the fake center, with the dock badge's label writes recorded instead of sent to
    /// `NSApplication` (the process-wide dock tile is not available to a test).
    private func makeManager(center: FakeNotificationCenter) -> (NotificationManager, LabelLog) {
        let labels = LabelLog()
        let badge = DockBadgeArbiter(labelWriter: { labels.values.append($0) })
        let manager = NotificationManager(center: center, badge: badge)
        return (manager, labels)
    }

    /// The badge is written on a channel task, so a test waits for the value it expects.
    private func settle(until condition: () -> Bool) async {
        var polls = 0
        while !condition(), polls < 2000 {
            polls += 1
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func testRequestPermissionCallsCenter() async {
        let fake = FakeNotificationCenter()
        let (manager, _) = makeManager(center: fake)

        await manager.requestPermissionIfUndecided(source: FakeReviewQueue())

        XCTAssertEqual(fake.requestedOptions, [.alert, .badge, .sound])
    }

    func testCheckPermissionStatusUpdatesFromCenter() async {
        let fake = FakeNotificationCenter()
        fake.authStatus = .authorized
        let (manager, _) = makeManager(center: fake)

        await manager.checkPermissionStatus()

        XCTAssertEqual(manager.permissionStatus, .authorized)
        XCTAssertTrue(manager.isAuthorized)
        XCTAssertFalse(manager.isDenied)
    }

    func testIsDeniedReturnsTrueForDeniedStatus() async {
        let fake = FakeNotificationCenter()
        fake.authStatus = .denied
        let (manager, _) = makeManager(center: fake)

        await manager.checkPermissionStatus()

        XCTAssertTrue(manager.isDenied)
        XCTAssertFalse(manager.isAuthorized)
    }

    func testScheduleNotificationsAddsRequests() {
        let fake = FakeNotificationCenter()
        let (manager, _) = makeManager(center: fake)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        let dueDate = formatter.string(from: Calendar.current.date(byAdding: .day, value: 2, to: Date())!)
        let doc = DocumentItem(
            path: "test.md",
            title: "Test Doc",
            documentDate: "",
            person: "",
            status: "open",
            dueDate: dueDate,
            confidence: 95,
            correspondent: "",
            documentType: "invoice"
        )

        manager.scheduleNotifications(documents: [doc], reviewCount: 2)

        XCTAssertTrue(fake.removedAll)
        XCTAssertFalse(fake.addedRequests.isEmpty)
    }

    func testCancelAllRemovesAndClearsBadge() async {
        let fake = FakeNotificationCenter()
        let (manager, _) = makeManager(center: fake)

        manager.cancelAll()

        XCTAssertTrue(fake.removedAll)
        await settle { fake.badgeCount == 0 }
        XCTAssertEqual(fake.badgeCount, 0)
    }

    // MARK: Launch (re-review R-1)

    /// A count an earlier session left on the badge is cleared by the launch refresh, with no vault
    /// event, once the authorization has been read. The launch never prompts for an authorized status.
    func testLaunchClearsAStaleCountWhenAuthorized() async {
        let fake = FakeNotificationCenter()
        fake.authStatus = .authorized
        fake.badgeCount = 4
        let (manager, _) = makeManager(center: fake)

        await manager.launch(source: FakeReviewQueue())
        await settle { fake.badgeCount == 0 }

        XCTAssertEqual(fake.badgeCount, 0, "the stale count is cleared at launch")
        XCTAssertNil(fake.requestedOptions, "an authorized status needs no prompt")
    }

    /// A first run: the status is undecided, the prompt is granted, and the badge is refreshed once
    /// after the grant with the count of the queue.
    func testAGrantAfterTheFirstPromptRefreshesTheBadge() async {
        let fake = FakeNotificationCenter()
        let queue = FakeReviewQueue()
        queue.reviewCount = 2
        let (manager, _) = makeManager(center: fake)

        await manager.launch(source: queue)
        await settle { fake.badgeCount == 2 }

        XCTAssertEqual(fake.requestedOptions, [.alert, .badge, .sound])
        XCTAssertEqual(fake.badgeCount, 2, "the refresh after the grant wrote the queue's count")
    }

    /// Denied: the launch never prompts (the system would show nothing, and the app must not ask
    /// again), it still clears a stale count through the arbiter, and it writes no label of its own.
    func testADeniedStatusNeverPromptsAndClearsAStaleCount() async {
        let fake = FakeNotificationCenter()
        fake.authStatus = .denied
        fake.badgeCount = 4
        let (manager, labels) = makeManager(center: fake)

        await manager.launch(source: FakeReviewQueue())
        await settle { fake.badgeCount == 0 }

        XCTAssertNil(fake.requestedOptions, "a denied status must not prompt")
        XCTAssertEqual(fake.badgeCount, 0, "the stale count is cleared even without permission")
        XCTAssertEqual(labels.values.compactMap { $0 }, [], "the app writes no job label at launch")
    }

    /// Re-review I-A: an authorized launch whose queue read fails has no count to show, so the count
    /// an earlier session left is zeroed at launch, through the arbiter, with no prompt.
    func testLaunchZeroesAStaleCountWhenTheQueueReadFails() async {
        let fake = FakeNotificationCenter()
        fake.authStatus = .authorized
        fake.badgeCount = 4
        let queue = FakeReviewQueue()
        queue.shouldThrow = true
        let (manager, _) = makeManager(center: fake)

        await manager.launch(source: queue)
        await settle { fake.badgeCount == 0 }

        XCTAssertEqual(queue.reads, 1, "the launch read the queue once, and the read failed")
        XCTAssertEqual(fake.badgeCount, 0, "a failed read at launch zeroes the stale count")
        XCTAssertNil(fake.requestedOptions, "an authorized status needs no prompt")
    }

    /// Re-review I-A, the other half: a transient read error on an ordinary refresh keeps the count
    /// the badge already has. Only the good read writes, so the writes are exactly [7].
    func testAnOrdinaryRefreshKeepsTheCountWhenTheQueueReadFails() async {
        let fake = FakeNotificationCenter()
        fake.authStatus = .authorized
        let queue = FakeReviewQueue()
        let (manager, _) = makeManager(center: fake)
        await manager.checkPermissionStatus()

        queue.shouldThrow = true
        await manager.refreshNotifications(source: queue)
        queue.shouldThrow = false
        queue.reviewCount = 7
        await manager.refreshNotifications(source: queue)
        await settle { fake.badgeWrites.count == 1 }

        XCTAssertEqual(fake.badgeWrites, [7], "the failed refresh wrote nothing")
    }

    /// Re-review M-C: a first launch with an undecided status writes the zero before the grant's count,
    /// asks once, and after the grant reads the queue exactly once: one refresh follows the grant.
    /// Characterization for the existing order: it passes before the I-A change too.
    func testANotDeterminedLaunchWritesZeroThenRefreshesOnceAfterTheGrant() async {
        let fake = FakeNotificationCenter()
        let queue = FakeReviewQueue()
        queue.reviewCount = 2
        let (manager, _) = makeManager(center: fake)

        await manager.launch(source: queue)
        await settle { fake.badgeWrites.count == 2 }

        XCTAssertEqual(fake.requestedOptions, [.alert, .badge, .sound], "the undecided launch asks once")
        XCTAssertEqual(queue.reads, 1, "no read before the grant; exactly one refresh after it")
        XCTAssertEqual(fake.badgeWrites, [0, 2], "zero first while undecided, then the grant's count")
    }
}
