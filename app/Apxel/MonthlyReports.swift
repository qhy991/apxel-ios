import ApxelKit
import SwiftUI
import UserNotifications

@Observable @MainActor
final class MonthlyReports: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MonthlyReports()
    nonisolated static let identifier = "org.example.apxel.monthly-expenses"
    private let center = UNUserNotificationCenter.current()
    var presented = false
    private(set) var opened = UUID()
    var month = Date()
    private(set) var enabled = !UserDefaults.standard.bool(forKey: "expenses.monthly.disabled")
    private(set) var updating = false
    private(set) var blocked = false
    private(set) var failed = false
    private(set) var next: Date?

    func open(_ date: Date) {
        opened = UUID()
        month = date
        presented = true
    }

    func setEnabled(_ value: Bool) {
        guard !updating else { return }
        enabled = value
        UserDefaults.standard.set(!value, forKey: "expenses.monthly.disabled")
        if value {
            Task { await sync(ask: true) }
        } else {
            center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
            next = nil
            failed = false
            blocked = false
        }
    }

    func sync(ask: Bool) async {
        guard !updating, enabled else { return }
        updating = true
        defer { updating = false }
        failed = false
        do {
            let settings = await center.notificationSettings()
            var status = settings.authorizationStatus
            if status == .notDetermined && ask && UIApplication.shared.applicationState == .active {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
                status = await center.notificationSettings().authorizationStatus
            }
            blocked = status == .denied
            guard [.authorized, .provisional, .ephemeral].contains(status) else {
                next = nil
                return
            }
            let content = UNMutableNotificationContent()
            content.title = word("Monthly spending report")
            content.body = word("See last month’s spending trends and category breakdown in Apxel.")
            content.sound = .default
            // Match the device's local time. One stable identifier prevents duplicate reminders.
            let trigger = UNCalendarNotificationTrigger(dateMatching: DateComponents(day: 1, hour: 9, minute: 0), repeats: true)
            let request = UNNotificationRequest(identifier: Self.identifier, content: content, trigger: trigger)
            try await center.add(request)
            let scheduled = await center.pendingNotificationRequests()
                .first { $0.identifier == Self.identifier }?.trigger as? UNCalendarNotificationTrigger
            next = scheduled?.nextTriggerDate()
            failed = next == nil
        } catch {
            failed = true
            next = nil
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let id = response.notification.request.identifier
        if id.hasPrefix(AgentAlerts.prefix) {
            await MainActor.run { AgentAlerts.shared.presented = true }
            return
        }
        guard id == Self.identifier else { return }
        // A notification may be tapped weeks after delivery.
        let date = ExpenseReport.previousMonth(for: response.notification.date)
        await open(date)
    }
}
