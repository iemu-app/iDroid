// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import UIKit
import UserNotifications

/// Android's notifications as the device's (`notificationPost`): each shows
/// in Notification Center with its application's name and icon, leaves when
/// Android removes it, and opening or clearing it on the device does the
/// same in Android. While Andarium is in front Android shows its own, so the
/// device's only lists them. The person is asked the first time one arrives
/// while Andarium is in front. The delegate is in place from launch, so a
/// notification the person opens to launch Andarium still reaches the guest
/// once it connects.
@MainActor
final class GuestNotifications: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let category = "android"
    private let center = UNUserNotificationCenter.current()
    private var send: ((HostServicesMessage) -> Void)?
    /// What the person did before a guest was there to hear it.
    private var waiting: [HostServicesMessage] = []

    override init() {
        super.init()
        center.delegate = self
        center.setNotificationCategories([UNNotificationCategory(
            identifier: Self.category, actions: [], intentIdentifiers: [], options: [.customDismissAction])])
    }

    func connect(_ send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
        for message in waiting { send(message) }
        waiting.removeAll()
    }

    /// The guest went away: its notifications can no longer open anything.
    func disconnect() {
        send = nil
        center.getDeliveredNotifications { delivered in
            let keys = delivered.filter { $0.request.content.categoryIdentifier == Self.category }
                .map(\.request.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: keys)
        }
    }

    func post(_ notification: HostServicesMessage.GuestNotification) {
        Task {
            guard await authorized() else { return }
            let content = UNMutableNotificationContent()
            content.title = notification.title.isEmpty ? notification.app : notification.title
            if !notification.title.isEmpty { content.subtitle = notification.app }
            content.body = notification.text
            content.threadIdentifier = notification.package
            content.categoryIdentifier = Self.category
            content.userInfo = ["key": notification.key]
            if let icon = notification.icon, let attachment = Self.attachment(icon) {
                content.attachments = [attachment]
            }
            try? await center.add(UNNotificationRequest(identifier: notification.key, content: content, trigger: nil))
        }
    }

    func remove(_ key: String) {
        center.removeDeliveredNotifications(withIdentifiers: [key])
        center.removePendingNotificationRequests(withIdentifiers: [key])
    }

    private func authorized() async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            guard UIApplication.shared.applicationState == .active else { return false }
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default:
            return false
        }
    }

    private static func attachment(_ png: Data) -> UNNotificationAttachment? {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "notification-\(UUID().uuidString).png", directoryHint: .notDirectory)
        guard (try? png.write(to: url)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "icon", url: url)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        notification.request.content.categoryIdentifier == Self.category ? [.list] : [.banner, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let key = response.notification.request.content.userInfo["key"] as? String else { return }
        let message: HostServicesMessage
        switch response.actionIdentifier {
        case UNNotificationDefaultActionIdentifier: message = .notificationOpen(key: key)
        case UNNotificationDismissActionIdentifier: message = .notificationDismiss(key: key)
        default: return
        }
        await MainActor.run {
            if let send { send(message) } else { waiting.append(message) }
        }
    }
}
