import AppKit
import UserNotifications

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// Whether notifications can be shown, as far as Settings needs to know.
    enum Permission: Equatable {
        /// Never asked; asking shows the system prompt.
        case notAsked
        case allowed
        /// Turned off in System Settings (or the prompt was declined). macOS won't prompt
        /// again, so the only way back on is System Settings.
        case off
    }

    func setUp() {
        UNUserNotificationCenter.current().delegate = self
        Task { _ = await requestPermission() }
    }

    func permission() async -> Permission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .denied: return .off
        default:
            // Allowed, but the user can still switch alerts off while leaving the app listed.
            return settings.alertSetting == .disabled ? .off : .allowed
        }
    }

    /// Shows the system prompt if the user hasn't been asked yet, and returns the result.
    func requestPermission() async -> Permission {
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            log.warning("Notification permission request failed: \(error.localizedDescription, privacy: .public)")
        }
        return await permission()
    }

    /// Opens this app's page in System Settings → Notifications.
    func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let urls = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)",
            "x-apple.systempreferences:com.apple.preference.notifications",
        ]
        for string in urls {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    func post(_ body: String) {
        let content = UNMutableNotificationContent()
        content.title = "Subs Watcher"
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
