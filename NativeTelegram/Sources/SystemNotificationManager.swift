import UIKit
import UserNotifications

/// Registers APNs with iOS and forwards Telegram's silent payloads to TDLib.
/// The APNs token is registered with Telegram only after TDLib is authorized.
@MainActor
final class SystemNotificationManager: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        Self.refreshAuthorizationStatus()
        return true
    }

    static func refreshAuthorizationStatus(interactive: Bool = false) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            Task { @MainActor in
                let service = TelegramService.shared
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    let permission = settings.authorizationStatus == .provisional ? "暫時允許" : "已允許"
                    var details = [
                        permission,
                        settings.lockScreenSetting == .enabled ? "鎖定畫面開啟" : "鎖定畫面未開啟",
                        settings.notificationCenterSetting == .enabled ? "通知中心開啟" : "通知中心未開啟",
                        settings.soundSetting == .enabled ? "聲音開啟" : "聲音未開啟"
                    ]
                    if settings.scheduledDeliverySetting == .enabled { details.append("定時摘要開啟") }
                    service.pushDiagnostics.permission = details.joined(separator: "，")
                    if interactive || service.pushDiagnostics.apple == .notRequested {
                        service.pushDiagnostics.apple = .waiting
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                case .denied:
                    service.pushDiagnostics.permission = "未允許"
                    if interactive, let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                case .notDetermined:
                    service.pushDiagnostics.permission = "尚未詢問"
                    if interactive { askForPermission() }
                @unknown default:
                    service.pushDiagnostics.permission = "狀態未知"
                }
            }
        }
    }

    private static func askForPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, error in
            Task { @MainActor in
                if let error {
                    TelegramService.shared.pushDiagnostics.permission = "詢問失敗，代碼 \((error as NSError).code)"
                } else {
                    refreshAuthorizationStatus()
                }
            }
        }
    }

    static func scheduleLockScreenTest() async -> String {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: break
        default: return "請先開啟 iOS 系統通知權限"
        }

        let content = UNMutableNotificationContent()
        content.title = "Accessi Gram 鎖屏測試"
        content.body = "這是本機測試通知，未透過 Telegram。"
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 20, repeats: false)
        do {
            try await center.add(UNNotificationRequest(identifier: "accessigram-lock-screen-test",
                                                       content: content, trigger: trigger))
            return "已排程，20 秒後送出本機通知。現在可以鎖屏測試。"
        } catch {
            return "本機通知排程失敗，代碼 \((error as NSError).code)"
        }
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        TelegramService.shared.registerPushToken(token)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        TelegramService.shared.pushTokenRegistrationFailed(error as NSError)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // A foreground banner alone can play a sound without leaving a list item.
        let settings = await center.notificationSettings()
        return settings.notificationCenterSetting == .enabled ? [.banner, .list, .sound, .badge] : [.banner, .sound, .badge]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let data = response.notification.request.content.userInfo
        let root = data.reduce(into: JSONObject()) { result, entry in
            if let key = entry.key as? String { result[key] = entry.value }
        }
        let custom = root.object("data").object("custom")
        let id = root.number("chat_id") != 0 ? root.number("chat_id") : custom.number("chat_id")
        if id != 0 { TelegramService.shared.notificationChatID = id }
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        let payload = userInfo.reduce(into: JSONObject()) { result, entry in
            if let key = entry.key as? String { result[key] = entry.value }
        }
        if application.applicationState == .background {
            let now = Date()
            UserDefaults.standard.set(now, forKey: PushNotificationDiagnostics.lastCallbackKey)
            TelegramService.shared.pushDiagnostics.lastBackgroundCallback = now
        }
        Task { @MainActor in
            TelegramService.shared.processPush(payload) { handled in
                completionHandler(handled ? .newData : .noData)
            }
        }
    }
}
