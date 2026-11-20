import Foundation
import AppKit
@preconcurrency import UserNotifications
import SymDeskCore

/// Manages macOS user notifications for due-date reminders and the review queue.
///
/// Owns `UNUserNotificationCenter` permission flow, schedules local notifications,
/// and exposes deep-link state so the SwiftUI layer can navigate to a document.
@MainActor
final class NotificationManager: NSObject, ObservableObject {
    static let shared = NotificationManager()

    @Published var permissionStatus: UNAuthorizationStatus = .notDetermined

    /// When the user taps a notification, this is set to the document path.
    /// ContentView observes it and opens the document.
    @Published var deepLinkedDocumentPath: String?

    /// Whether the in-app permission-denied banner should be shown.
    var isDenied: Bool { permissionStatus == .denied }

    /// Whether notifications are enabled (authorized or provisional).
    var isAuthorized: Bool {
        permissionStatus == .authorized || permissionStatus == .provisional
    }

    private let scheduler = NotificationScheduler(leadTimeDays: 1)
    let center: NotificationCenterProviding
    /// The Dock badge has one owner: the review count goes through it, so a running transcription
    /// job's badge is neither overwritten by a refresh nor wiped when the job ends.
    private let badge: DockBadgeArbiter

    init(
        center: NotificationCenterProviding = UserNotificationCenterAdapter(),
        badge: DockBadgeArbiter = .shared
    ) {
        self.center = center
        self.badge = badge
        // One ordered channel for the count writes: each is awaited before the next (re-review M-2).
        let countChannel = DockBadgeCountChannel { count in
            _ = try? await center.setBadgeCount(count)
        }
        super.init()
        badge.countWriter = { countChannel.send($0) }
        center.setDelegate(self)
    }

    // MARK: - Permission

    /// Asks for permission only while the status is undecided. A denied or an authorized status
    /// never prompts. A grant refreshes the badge once (re-review R-1).
    func requestPermissionIfUndecided(source: any ReviewQueueSource) async {
        guard permissionStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        await checkPermissionStatus()
        if isAuthorized {
            await refreshNotifications(source: source)
        }
    }

    func checkPermissionStatus() async {
        permissionStatus = await center.authorizationStatus()
    }

    // MARK: - Scheduling

    /// The launch sequence (re-review R-1). The authorization is read before the first refresh, so
    /// the refresh sees the status the system reports and not the `.notDetermined` default. Without
    /// that, the refresh returned before the badge was written and a count from the previous session
    /// survived. A grant from the first-run prompt refreshes once more.
    ///
    /// Re-review I-A: an authorized launch whose queue read fails (no vault during onboarding, or a
    /// read error) has no count to show, so it zeroes the badge too. Only the launch does this. An
    /// ordinary refresh keeps the count it had on a transient read error (its `catch` does not zero).
    func launch(source: any ReviewQueueSource) async {
        await checkPermissionStatus()
        if isAuthorized {
            do {
                let queue = try await source.notificationQueue()
                scheduleNotifications(documents: queue.documents, reviewCount: queue.reviewCount)
            } catch {
                print("NotificationManager: launch refresh failed – \(error)")
                badge.setReviewCount(0)
            }
        } else {
            badge.setReviewCount(0)
        }
        await requestPermissionIfUndecided(source: source)
    }

    /// Fetches documents and review queue from the core, then cancels all
    /// pending notifications and reschedules fresh ones.
    func refreshNotifications(with core: DeskCore) async {
        await refreshNotifications(source: core)
    }

    func refreshNotifications(source: any ReviewQueueSource) async {
        guard isAuthorized else {
            // Nothing is scheduled without permission, but a count an earlier session wrote must not
            // survive the launch. The arbiter writes it through the notification center, zero included.
            badge.setReviewCount(0)
            return
        }

        do {
            let queue = try await source.notificationQueue()
            scheduleNotifications(documents: queue.documents, reviewCount: queue.reviewCount)
        } catch {
            print("NotificationManager: refresh failed – \(error)")
        }
    }

    /// Schedules notifications for the given documents and updates the dock badge.
    func scheduleNotifications(documents: [DocumentItem], reviewCount: Int) {
        center.removeAllPendingNotificationRequests()

        let dueNotifications = scheduler.upcomingDueNotifications(from: documents)
        for note in dueNotifications {
            let content = UNMutableNotificationContent()
            content.title = note.title
            content.body = note.body
            content.sound = .default
            content.categoryIdentifier = "due_date"
            content.userInfo = ["documentPath": note.documentPath]

            let components = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute],
                from: note.fireDate
            )
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)

            let request = UNNotificationRequest(
                identifier: "due-\(note.id.hashValue)",
                content: content,
                trigger: trigger
            )
            center.add(request)
        }

        badge.setReviewCount(reviewCount)
    }

    func cancelAll() {
        center.removeAllPendingNotificationRequests()
        badge.setReviewCount(0)
    }
}

/// What a badge refresh reads from the vault: the documents for the due-date reminders and the size
/// of the review queue. `DeskCore` is the production source; tests inject a fake.
struct ReviewQueueSnapshot: Equatable {
    let documents: [DocumentItem]
    let reviewCount: Int
}

@MainActor
protocol ReviewQueueSource: AnyObject {
    func notificationQueue() async throws -> ReviewQueueSnapshot
}

extension DeskCore: ReviewQueueSource {
    func notificationQueue() async throws -> ReviewQueueSnapshot {
        let documents = try await docsList()
        let reviewDocs = try await docsReview()
        return ReviewQueueSnapshot(documents: documents, reviewCount: reviewDocs.count)
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension NotificationManager: UNUserNotificationCenterDelegate {
    /// Called when the user taps a notification while the app is in the foreground.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    /// Called when the user taps a notification (app in background or foreground).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let docPath = userInfo["documentPath"] as? String {
            Task { @MainActor [weak self] in
                self?.deepLinkedDocumentPath = docPath
            }
        }
        completionHandler()
    }

    /// Opens System Settings for notifications when the user clicks the Settings
    /// button in the notification permission prompt.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        openSettingsFor notification: UNNotification?
    ) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications?PrivacyNotificationCenter") {
            Task { @MainActor in
                NSWorkspace.shared.open(url)
            }
        }
    }
}
