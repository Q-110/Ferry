import Foundation
import UserNotifications

enum LocalNotificationService {
    static func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .sound]
            )
        } catch {
            return false
        }
    }

    static func notifyTransferCompleted(name: String, received: Bool) {
        let content = UNMutableNotificationContent()
        content.title = received ? "文件已接收" : "文件已发送"
        content.body = name
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
