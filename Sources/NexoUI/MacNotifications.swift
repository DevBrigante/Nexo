import Foundation
import UserNotifications

/// The notifications of macOS, only for the reminders the person wants there too.
@MainActor
protocol MacNotifications {
    /// macOS asks the person the first time, and remembers the answer.
    func allow() async -> Bool
    /// `title` is all that leaves the window.
    func post(title: String)
}

/// For the tests, and for a program that is not in an app.
struct NoMacNotifications: MacNotifications {
    func allow() async -> Bool { false }
    func post(title: String) {}
}

struct SystemNotifications: MacNotifications {
    /// Out of an app, macOS ends the program that asks for its notifications.
    static func current() -> any MacNotifications {
        Bundle.main.bundleIdentifier == nil || Bundle.main.bundleURL.pathExtension != "app"
            ? NoMacNotifications() : SystemNotifications()
    }

    func allow() async -> Bool {
        await withCheckedContinuation { continuation in
            // The answer comes in a thread of its own.
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { @Sendable isAllowed, _ in
                continuation.resume(returning: isAllowed)
            }
        }
    }

    func post(title: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.sound = .default
        // With nothing of the note, nor of the project, in its name.
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { @Sendable _ in }
    }
}
