import Foundation
import UserNotifications

@MainActor
protocol NotificationDelivering {
    func requestAuthorization() async -> Bool
    /// Returns whether macOS accepted the notification.
    func deliver(identifier: String, title: String, body: String, section: DashboardSection) async -> Bool
}

@MainActor
final class SystemNotificationDelivery: NotificationDelivering {
    private let center = UNUserNotificationCenter.current()

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func deliver(identifier: String, title: String, body: String, section: DashboardSection) async -> Bool {
        guard [.authorized, .provisional].contains(await center.notificationSettings().authorizationStatus) else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["section": section.rawValue]
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            return true
        } catch { return false }
    }
}

@MainActor
final class NotificationCoordinator {
    private let delivery: any NotificationDelivering
    private let now: () -> Date
    private var delivered = Set<String>()
    /// Keyed by attempt, so a reset during delivery is not undone when it finishes.
    private var attempts: [String: UUID] = [:]
    private var failures: [String: Date] = [:]
    /// Callers repeat themselves with every reading of the player.
    static let retryInterval: TimeInterval = 60

    init(delivery: any NotificationDelivering = SystemNotificationDelivery(), now: @escaping () -> Date = Date.init) {
        self.delivery = delivery
        self.now = now
    }

    func requestAuthorization() async -> Bool {
        let isGranted = await delivery.requestAuthorization()
        if isGranted { failures.removeAll() }
        return isGranted
    }

    func notifyOnce(key: String, title: String, body: String, section: DashboardSection) async {
        guard !delivered.contains(key), attempts[key] == nil else { return }
        if let failedAt = failures[key], now().timeIntervalSince(failedAt) < Self.retryInterval { return }
        let attempt = UUID()
        attempts[key] = attempt
        let isDelivered = await delivery.deliver(identifier: "aura.\(key)", title: title, body: body, section: section)
        guard attempts[key] == attempt else { return }
        attempts[key] = nil
        if isDelivered {
            delivered.insert(key)
            failures[key] = nil
        } else {
            failures[key] = now()
        }
    }

    func reset(_ key: String) {
        delivered.remove(key)
        attempts[key] = nil
        failures[key] = nil
    }
}

extension Notification.Name {
    static let auraOpenSection = Notification.Name("AuraOpenSection")
    static let auraPrivateModeIntent = Notification.Name("AuraPrivateModeIntent")
}
