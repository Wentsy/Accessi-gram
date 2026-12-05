import Foundation

/// These are separate observations: allowing alerts does not register with
/// APNs, and Telegram accepting registration does not prove delivery.
struct PushNotificationDiagnostics {
    static let lastCallbackKey = "pushDiagnosticsLastBackgroundCallback"
    static let lastLocalMessageAlertKey = "pushDiagnosticsLastLocalMessageAlert"

    enum Apple: Equatable {
        case notRequested, waiting, tokenReceived
        case failed(domain: String, code: Int)

        var spoken: String {
            switch self {
            case .notRequested: return "尚未要求註冊"
            case .waiting: return "等候 Apple 回覆"
            case .tokenReceived: return "已取得裝置代碼"
            case let .failed(domain, code):
                if domain == NSCocoaErrorDomain, code == 3000 {
                    return "註冊失敗，代碼 3000，請核對簽名的推播權限"
                }
                return "註冊失敗，\(domain) \(code)"
            }
        }
    }

    enum Telegram {
        case waitingForApple, waitingForLogin, waiting, unexpectedReply
        case accepted(sandbox: Bool)
        case failed(code: Int64, reason: String)

        var spoken: String {
            switch self {
            case .waitingForApple: return "等候 Apple 裝置代碼"
            case .waitingForLogin: return "等候現有登入連線"
            case .waiting: return "等候 Telegram 回覆"
            case .unexpectedReply: return "收到未知回覆"
            case let .accepted(sandbox):
                return "已接受註冊，使用\(sandbox ? "測試" : "正式")環境，尚未驗證送達"
            case let .failed(code, reason):
                // Only show known reason codes, never a raw response or token.
                switch reason {
                case "APP_PUSH_APIKEY_MISSING", "TOKEN_WAS_INVALIDATED", "DEVICE_TOKEN_INVALID", "TOKEN_INVALID":
                    return "註冊失敗，\(code) \(reason)"
                default:
                    return "註冊失敗，代碼 \(code)"
                }
            }
        }
    }

    var permission = "正在查詢"
    var apple: Apple = .notRequested
    var telegram: Telegram = .waitingForApple
    var lastBackgroundCallback: Date? = nil
    var lastLocalMessageAlert: Date? = nil

    var spoken: String {
        "iOS 通知權限：\(permission)。Apple 推播：\(apple.spoken)。Telegram 註冊：\(telegram.spoken)。主 App 背景回呼：\(timestamp(lastBackgroundCallback))。本機訊息通知排程：\(timestamp(lastLocalMessageAlert))"
    }

    private func timestamp(_ date: Date?) -> String {
        date.map {
            DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .medium)
        } ?? "尚無紀錄"
    }
}
