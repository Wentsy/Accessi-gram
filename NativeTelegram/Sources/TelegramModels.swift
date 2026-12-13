import Foundation
import UniformTypeIdentifiers
import Combine

struct TelegramContact: Identifiable {
    let id: Int64
    let name: String
}

typealias JSONObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func object(_ key: String) -> JSONObject { self[key] as? JSONObject ?? [:] }
    func objects(_ key: String) -> [JSONObject] { self[key] as? [JSONObject] ?? [] }
    func text(_ key: String) -> String { self[key] as? String ?? "" }
    // The TDLib JSON API sends int64 values as decimal strings.
    func number(_ key: String) -> Int64 {
        if let value = self[key] as? NSNumber { return value.int64Value }
        if let value = self[key] as? String { return Int64(value) ?? 0 }
        return 0
    }
    func intIDs(_ key: String) -> [Int64] {
        (self[key] as? [Any] ?? []).compactMap {
            if let value = $0 as? NSNumber { return value.int64Value }
            if let value = $0 as? String { return Int64(value) }
            return nil
        }
    }
    func flag(_ key: String) -> Bool { self[key] as? Bool ?? false }
}

struct BotSlashCommand: Identifiable {
    let command: String
    let description: String
    var id: String { command }

    var spoken: String {
        let label = "/" + command
        return description.isEmpty ? label : "\(label)，\(description)"
    }
}

struct BotButton: Identifiable {
    let id: String
    let title: String
    let kind: String
    let value: String

    init(_ json: JSONObject, index: Int) {
        title = json.text("text")
        let type = json.object("type")
        kind = type.text("@type")
        value = type.text("url").isEmpty ? type.text("data") : type.text("url")
        id = "\(index):\(title):\(kind)"
    }
}

struct TelegramChat: Identifiable, Equatable {
    let id: Int64
    var title: String
    var order: Int64
    var unreadCount: Int
    var isMarkedAsUnread: Bool
    var lastMessageID: Int64
    var canDeleteForAllUsers: Bool
    var canDeleteOnlyForSelf: Bool
    var isChannel: Bool
    var lastPreview: String
    var type: String
    var isPinned: Bool
    var isArchived: Bool

    init(_ raw: JSONObject) {
        id = raw.number("id")
        title = raw.text("title")
        unreadCount = Int(raw.number("unread_count"))
        isMarkedAsUnread = raw.flag("is_marked_as_unread")
        lastMessageID = raw.object("last_message").number("id")
        canDeleteForAllUsers = raw.flag("can_be_deleted_for_all_users")
        canDeleteOnlyForSelf = raw.flag("can_be_deleted_only_for_self")
        isChannel = raw.object("type").flag("is_channel")
        let positions = raw.objects("positions")
        let main = positions.first {
            $0.object("list").text("@type") == "chatListMain" && $0.number("order") > 0
        }
        let archive = positions.first {
            $0.object("list").text("@type") == "chatListArchive" && $0.number("order") > 0
        }
        order = (main ?? archive ?? [:]).number("order")
        isPinned = (main ?? archive ?? [:]).flag("is_pinned")
        isArchived = main == nil && archive != nil
        type = raw.object("type").text("@type")
        let content = raw.object("last_message").object("content")
        lastPreview = content.object("text").text("text")
        if lastPreview.isEmpty {
            lastPreview = content.text("@type").replacingOccurrences(of: "message", with: "")
        }
    }

    var isGroupOrChannel: Bool {
        type == "chatTypeBasicGroup" || type == "chatTypeSupergroup"
    }

    var removalTitle: String {
        isGroupOrChannel ? (isChannel ? "離開頻道" : "退出群組") : "刪除對話"
    }

    var spoken: String {
        let count = unreadCount > 0 ? "，\(unreadCount) 則未讀" : (isMarkedAsUnread ? "，標記未讀" : "")
        return "\(title)\(count)，\(lastPreview)"
    }
}

struct TelegramMessageLink: Equatable {
    let title: String
    let address: String
    let isHidden: Bool

    static func from(_ formatted: JSONObject) -> [TelegramMessageLink] {
        let text = formatted.text("text")
        let nsText = text as NSString
        var links: [TelegramMessageLink] = []
        for entity in formatted.objects("entities") {
            let kind = entity.object("type").text("@type")
            guard kind == "textEntityTypeUrl" || kind == "textEntityTypeTextUrl" else { continue }
            let range = NSRange(location: Int(entity.number("offset")), length: Int(entity.number("length")))
            guard range.length > 0, NSMaxRange(range) <= nsText.length else { continue }
            let label = nsText.substring(with: range)
            let target = kind == "textEntityTypeTextUrl"
                ? entity.object("type").text("url") : label
            let bareHost = target.split(separator: "/").first.map { $0.lowercased() } ?? ""
            let addScheme = target.hasPrefix("www.") || ["t.me", "telegram.me", "telegram.dog"].contains(bareHost)
            let address = addScheme ? "https://" + target : target
            guard let url = URL(string: address),
                  ["http", "https", "tg"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil else { continue }
            let link = TelegramMessageLink(title: label, address: address,
                                           isHidden: kind == "textEntityTypeTextUrl")
            if !links.contains(link) { links.append(link) }
        }
        // Some older messages have no TDLib URL entities; still expose plain URLs.
        let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for match in detector.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            guard let url = match.url,
                  ["http", "https", "tg"].contains(url.scheme?.lowercased() ?? ""),
                  !links.contains(where: { $0.address == url.absoluteString }) else { continue }
            links.append(TelegramMessageLink(
                title: nsText.substring(with: match.range),
                address: url.absoluteString, isHidden: false
            ))
        }
        return links
    }
}

struct TelegramReaction: Equatable {
    let emoji: String
    let count: Int
    let isChosen: Bool
}

struct TelegramMessage: Identifiable, Equatable {
    let id: Int64
    let chatID: Int64
    var sender: String
    var body: String
    var links: [TelegramMessageLink]
    let date: Date
    var fileID: Int
    var documentName = ""
    var isVideoAttachment = false
    var fileKind: String
    var outgoing: Bool
    var buttons: [BotButton]
    var keyboardButtons: [BotButton]
    var translated: String?
    var replyID: Int64
    var reactions: [TelegramReaction]

    static func readReactions(_ interaction: JSONObject) -> [TelegramReaction] {
        interaction.object("reactions").objects("reactions").compactMap { item in
            let type = item.object("type")
            guard type.text("@type") == "reactionTypeEmoji" else { return nil }
            return TelegramReaction(
                emoji: type.text("emoji"),
                count: Int(item.number("total_count")),
                isChosen: item.flag("is_chosen")
            )
        }
    }

    var spoken: String {
        let result = translated.map { "，翻譯：\($0)" } ?? ""
        let timestamp = Self.timestamp.string(from: date)
        let reactionSummary = reactions.isEmpty ? "" : "，表情回應：" +
            reactions.map {
                "\($0.emoji) \($0.count)" + ($0.isChosen ? "，我已回應" : "")
            }.joined(separator: "，")
        return "\(sender)，\(body)\(result)\(reactionSummary)，\(timestamp)"
    }

    static let timestamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_TW")
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.sender == rhs.sender && lhs.body == rhs.body &&
        lhs.links == rhs.links &&
        lhs.fileID == rhs.fileID && lhs.translated == rhs.translated &&
        lhs.reactions == rhs.reactions &&
        lhs.buttons.map(\.id) == rhs.buttons.map(\.id)
    }

    init(_ raw: JSONObject, users: [Int64: String], chats: [Int64: TelegramChat]) {
        id = raw.number("id")
        chatID = raw.number("chat_id")
        outgoing = raw.flag("is_outgoing")
        date = Date(timeIntervalSince1970: TimeInterval(raw.number("date")))
        replyID = raw.object("reply_to").number("message_id")
        reactions = Self.readReactions(raw.object("interaction_info"))
        let from = raw.object("sender_id")
        if outgoing {
            sender = "我"
        } else if from.text("@type") == "messageSenderUser" {
            let userID = from.number("user_id")
            sender = users[userID] ?? "使用者 \(userID)"
        } else if from.text("@type") == "messageSenderChat" {
            let senderChat = from.number("chat_id")
            sender = chats[senderChat]?.title ?? "頻道"
        } else {
            sender = "系統"
        }

        let content = raw.object("content")
        let type = content.text("@type")
        fileID = 0
        fileKind = ""
        var prefix = ""
        var caption = ""
        switch type {
        case "messageText":
            caption = content.object("text").text("text")
        case "messagePhoto":
            prefix = "照片"
            caption = content.object("caption").text("text")
            fileID = Int(content.object("photo").objects("sizes").last?.object("photo").number("id") ?? 0)
            fileKind = "photo"
        case "messageVideo":
            prefix = "影片"
            caption = content.object("caption").text("text")
            fileID = Int(content.object("video").object("video").number("id"))
            fileKind = "video"
        case "messageVoiceNote":
            let length = content.object("voice_note").number("duration")
            prefix = "語音訊息，\(length) 秒"
            fileID = Int(content.object("voice_note").object("voice").number("id"))
            fileKind = "voice"
        case "messageAudio":
            prefix = "音訊 \(content.object("audio").text("title"))"
            caption = content.object("caption").text("text")
            fileID = Int(content.object("audio").object("audio").number("id"))
            fileKind = "audio"
        case "messageAnimation":
            prefix = "動態圖片"
            caption = content.object("caption").text("text")
            fileID = Int(content.object("animation").object("animation").number("id"))
            fileKind = "video"
        case "messageDocument":
            let filename = content.object("document").text("file_name")
            documentName = filename
            let ext = (filename as NSString).pathExtension.lowercased()
            let audioExtensions: Set<String> = [
                "mp3", "m4a", "aac", "wav", "aiff", "aif", "caf", "ogg", "opus", "flac"
            ]
            let isAudio = audioExtensions.contains(ext)
            prefix = isAudio ? "音訊 \(filename)" : "檔案 \(filename)"
            caption = content.object("caption").text("text")
            fileID = Int(content.object("document").object("document").number("id"))
            fileKind = isAudio ? "audio" : "document"
        case "messageSticker":
            prefix = "貼圖 \(content.object("sticker").text("emoji"))"
        case "messageVideoNote":
            prefix = "圓形影片"
            fileID = Int(content.object("video_note").object("video").number("id"))
            fileKind = "video"
        case "messagePoll":
            prefix = "投票"
            caption = content.object("poll").object("question").text("text")
            let options = content.object("poll").objects("options")
            if !options.isEmpty {
                caption += "，選項：" + options.map { $0.object("text").text("text") }.joined(separator: "，")
            }
        case "messageContact":
            prefix = "聯絡人"
            caption = content.object("contact").text("first_name") + " " + content.object("contact").text("last_name")
        case "messageLocation":
            prefix = "位置資訊"
        case "messagePinMessage":
            prefix = "置頂訊息"
        case "messageChatAddMembers":
            prefix = "成員加入群組"
        case "messageChatDeleteMember":
            prefix = "成員離開群組"
        default:
            prefix = type.replacingOccurrences(of: "message", with: "")
        }
        let document = content.object("document")
        isVideoAttachment = type == "messageVideo" || type == "messageVideoNote" ||
            (type == "messageDocument" && (document.text("mime_type").hasPrefix("video/") ||
                UTType(filenameExtension: (document.text("file_name") as NSString).pathExtension)?.conforms(to: .movie) == true))
        body = [prefix, caption].filter { !$0.isEmpty }.joined(separator: "，")
        if body.isEmpty { body = "空白訊息" }
        let formatted = type == "messageText" ? content.object("text") : content.object("caption")
        links = TelegramMessageLink.from(formatted)

        let markup = raw.object("reply_markup")
        let rows = markup["rows"] as? [[JSONObject]] ?? []
        let buttons = rows.flatMap { $0 }
        if markup.text("@type") == "replyMarkupInlineKeyboard" {
            self.buttons = buttons.enumerated().map { BotButton($0.element, index: $0.offset) }
            keyboardButtons = []
        } else if markup.text("@type") == "replyMarkupShowKeyboard" {
            self.buttons = []
            keyboardButtons = buttons.enumerated().map { BotButton($0.element, index: $0.offset) }
        } else {
            self.buttons = []
            keyboardButtons = []
        }
    }
}

@MainActor
final class MessageThread: ObservableObject {
    let chatID: Int64
    @Published var messages: [TelegramMessage] = []
    @Published var loading = false
    @Published var hasMore = true
    @Published var replyTo: TelegramMessage?
    @Published var translationCache: [Int64: String] = [:]
    @Published var focusMessageID: Int64?
    var hasOpened = false
    var isInitialized = false
    var paginationStallCount = 0

    init(chatID: Int64) { self.chatID = chatID }

    func merge(_ incoming: [TelegramMessage]) {
        guard !incoming.isEmpty else { return }
        // The common live-delivery path is already in ID order.
        if incoming.count == 1, var message = incoming.first,
           let last = messages.last, message.id > last.id {
            message.translated = translationCache[message.id]
            messages.append(message)
            return
        }
        var byID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        for var message in incoming {
            message.translated = translationCache[message.id]
            byID[message.id] = message
        }
        messages = byID.values.sorted { $0.id < $1.id }
    }

    func updateReactions(_ messageID: Int64, interaction: JSONObject) {
        if let index = messages.firstIndex(where: { $0.id == messageID }) {
            messages[index].reactions = TelegramMessage.readReactions(interaction)
        }
    }

    func remove(_ ids: Set<Int64>) {
        messages.removeAll { ids.contains($0.id) }
    }

    func setTranslation(_ id: Int64, translated: String) {
        translationCache[id] = translated
        if let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index].translated = translated
        }
    }
}
