import Foundation
import UserNotifications
import CrosslaneCore

final class LinkNotifier: @unchecked Sendable {
    private let center = UNUserNotificationCenter.current()

    func requestPermission() async -> Bool {
        do { return try await center.requestAuthorization(options: [.alert, .sound]) }
        catch { return false }
    }

    func notify(role: LinkRole, isUp: Bool) {
        let content = UNMutableNotificationContent()
        content.title = "CrossLane link \(isUp ? "restored" : "disconnected")"
        content.body = role == .wifi ? "Wi-Fi is \(isUp ? "available" : "unavailable")." : "Phone tethering is \(isUp ? "available" : "unavailable")."
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "crosslane-\(role.rawValue)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? center.add(request)
    }
}
