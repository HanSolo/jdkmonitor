import Foundation
import UserNotifications

nonisolated enum AlertKind: String, Hashable, Sendable {
    case deadlock
    case heapPressure
    case fullGCStorm

    var label: String {
        switch self {
        case .deadlock:     "Deadlock"
        case .heapPressure: "Heap > 90 %"
        case .fullGCStorm:  "Frequent full GCs"
        }
    }
}

nonisolated enum Alerts {
    static func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound])
    }

    static func post(title: String, body: String, id: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}
