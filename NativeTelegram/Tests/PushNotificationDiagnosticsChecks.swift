import Foundation

@main
struct PushNotificationDiagnosticsChecks {
    static func main() {
        var status = PushNotificationDiagnostics()

        status.apple = .failed(domain: NSCocoaErrorDomain, code: 3000)
        status.permission = "已允許"
        precondition(status.spoken.contains("iOS 通知權限：已允許"))
        precondition(status.spoken.contains("Apple 推播：註冊失敗，代碼 3000"))
        precondition(status.spoken.contains("Telegram 註冊：等候 Apple 裝置代碼"))

        status.apple = .tokenReceived
        status.telegram = .accepted(sandbox: false)
        status.permission = "已允許，鎖定畫面未開啟，通知中心開啟"
        precondition(status.spoken.contains("鎖定畫面未開啟，通知中心開啟"))
        precondition(status.spoken.contains("Apple 推播：已取得裝置代碼"))
        precondition(status.spoken.contains("已接受註冊，使用正式環境，尚未驗證送達"))
        status.telegram = .accepted(sandbox: true)
        precondition(status.spoken.contains("使用測試環境"))

        status.telegram = .failed(code: 400, reason: "APP_PUSH_APIKEY_MISSING")
        precondition(status.spoken.contains("400 APP_PUSH_APIKEY_MISSING"))
        status.telegram = .failed(code: 400, reason: "untrusted raw server detail")
        precondition(status.spoken.contains("Telegram 註冊：註冊失敗，代碼 400"))
        precondition(!status.spoken.contains("untrusted raw server detail"))

        precondition(status.spoken.contains("主 App 背景回呼：尚無紀錄"))
        precondition(status.spoken.contains("本機訊息通知排程：尚無紀錄"))
        status.lastLocalMessageAlert = Date(timeIntervalSince1970: 1_700_000_000)
        precondition(status.spoken.contains("主 App 背景回呼：尚無紀錄"))
        precondition(!status.spoken.contains("本機訊息通知排程：尚無紀錄"))
        status.lastBackgroundCallback = status.lastLocalMessageAlert
        precondition(!status.spoken.contains("主 App 背景回呼：尚無紀錄"))
        print("Push diagnostic status checks passed")
    }
}
