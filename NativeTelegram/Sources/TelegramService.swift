import Foundation
import Combine
import Security
import UIKit
import UserNotifications
import AudioToolbox
import CoreHaptics
import TDLibFramework

typealias TDCallback = (JSONObject) -> Void

enum AuthStage: String {
    case credentials, phone, code, password, email, emailCode, qr, ready, unknown
}

enum KeychainAPI {
    static let account = "org.accessigram.native.telegram"
    static let databaseAccount = "org.accessigram.native.database"

    static func save(id: Int, hash: String) {
        let data = try! JSONSerialization.data(withJSONObject: ["id": id, "hash": hash])
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func databaseKey() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: databaseAccount,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var found: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess {
            return (found as! Data).base64EncodedString()
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let data = Data(bytes)
        var attributes = query
        attributes.removeValue(forKey: kSecMatchLimit as String)
        attributes.removeValue(forKey: kSecReturnData as String)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
        return data.base64EncodedString()
    }

    static func load() -> (Int, String)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var found: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess {
            let json = try! JSONSerialization.jsonObject(with: found as! Data) as! JSONObject
            return (Int(json.number("id")), json.text("hash"))
        }
        // OC can embed credentials in the compiled app's Info.plist without
        // committing personal API secrets to this public repository.
        let info = Bundle.main.infoDictionary ?? [:]
        let bundledID = (info["TelegramAPIID"] as? String) ?? "\(info["TelegramAPIID"] as? Int ?? 0)"
        let bundledHash = info["TelegramAPIHash"] as? String ?? ""
        guard let id = Int(bundledID), id > 0, !bundledHash.isEmpty else { return nil }
        save(id: id, hash: bundledHash)
        return (id, bundledHash)
    }
}

@MainActor
final class TelegramService: ObservableObject {
    static let shared = TelegramService()

    @Published var authStage: AuthStage = .credentials
    @Published var pendingChatLink: URL?

    func openLink(_ url: URL) {
        let host = url.host?.lowercased() ?? ""
        if url.scheme?.lowercased() == "tg" ||
            (["http", "https"].contains(url.scheme?.lowercased() ?? "") &&
             (["t.me", "telegram.me", "telegram.dog"].contains(host) || host.hasSuffix(".t.me"))) {
            pendingChatLink = url
        } else {
            UIApplication.shared.open(url)
        }
    }

    @Published var qrLink = ""
    @Published var errorMessage = ""
    @Published var chats: [TelegramChat] = []
    @Published var searchResults: [TelegramChat] = []
    @Published var archived = false
    @Published var loadingChats = false
    @Published var chatSyncStatus = "等待同步聊天"
    @Published var hasLoadedChatList = false
    @Published var moreChatsAvailable = true
    @Published var passwordHint = ""
    @Published var contacts: [TelegramContact] = []
    @Published var pushDiagnostics = PushNotificationDiagnostics(
        lastBackgroundCallback: UserDefaults.standard.object(forKey: PushNotificationDiagnostics.lastCallbackKey) as? Date,
        lastLocalMessageAlert: UserDefaults.standard.object(forKey: PushNotificationDiagnostics.lastLocalMessageAlertKey) as? Date
    )
    @Published var notificationChatID: Int64?
    @Published var foregroundVibrationEnabled =
        UserDefaults.standard.object(forKey: "foregroundMessageVibration") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(foregroundVibrationEnabled,
                                      forKey: "foregroundMessageVibration")
        }
    }

    private var clientID: Int32 = 0
    private var apiID = 0
    private var apiHash = ""
    private var callbacks: [String: TDCallback] = [:]
    private var chatsByID: [Int64: TelegramChat] = [:]
    private var users: [Int64: String] = [:]
    private var threads: [Int64: MessageThread] = [:]
    private var requestedUsers = Set<Int64>()
    private var receiverStarted = false
    private var chatListLimit = 100
    private var parametersRequested = false
    private var authorizedSince = Date.distantFuture
    private var alreadyVibrated = Set<String>()
    private var recentVibrationIDs: [String] = []
    private var currentPushToken = ""
    private var registeredPushToken = ""
    private var pushRegistrationAttempt: UUID?
    private var visibleChatID: Int64?
    private var tapEngine: CHHapticEngine?
    private let notificationTap = UIImpactFeedbackGenerator(style: .medium)
    private var mutedVibrationChats = Set(UserDefaults.standard.stringArray(forKey: "mutedVibrationChats") ?? [])

    func chatVibrationEnabled(_ chatID: Int64) -> Bool {
        !mutedVibrationChats.contains(String(chatID))
    }

    func toggleChatVibration(_ chatID: Int64) {
        let key = String(chatID)
        if mutedVibrationChats.remove(key) == nil { mutedVibrationChats.insert(key) }
        UserDefaults.standard.set(Array(mutedVibrationChats), forKey: "mutedVibrationChats")
    }

    private var lastChatTap = Date.distantPast
    private var lastOtherChatVibration = Date.distantPast
    private var foregroundObserver: NSObjectProtocol?
    private var reconciliationInProgress = Set<Int64>()
    private var connectionWasInterrupted = false

    private init() {
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                SystemNotificationManager.refreshAuthorizationStatus()
                self?.reconcileOpenedChats()
            }
        }
    }

    func start() {
        guard clientID == 0 else { return }
        if let (id, hash) = KeychainAPI.load() { connect(apiID: id, apiHash: hash) }
    }

    func configure(id: Int, hash: String) {
        KeychainAPI.save(id: id, hash: hash)
        connect(apiID: id, apiHash: hash)
    }

    private func connect(apiID: Int, apiHash: String) {
        self.apiID = apiID
        self.apiHash = apiHash

        clientID = td_create_client_id()
        if !receiverStarted {
            receiverStarted = true
            DispatchQueue.global(qos: .userInitiated).async {
                while true {
                    if let output = td_receive(0.5) {
                        let message = String(cString: output)
                        let json = try! JSONSerialization.jsonObject(with: Data(message.utf8)) as! JSONObject
                        Task { @MainActor in self.handle(json) }
                    }
                }
            }
        }
        // State notifications and getAuthorizationState can arrive out of order.
        // handleAuth is idempotent and sends parameters only once.
        request("getAuthorizationState") { [weak self] response in
            if response.text("@type").hasPrefix("authorizationState") {
                self?.handleAuth(response)
            }
        }
    }

    func request(_ method: String, _ arguments: JSONObject = [:], completion: TDCallback? = nil) {
        var payload = arguments
        payload["@type"] = method
        if let completion {
            let extra = UUID().uuidString
            payload["@extra"] = extra
            callbacks[extra] = completion
        }
        let data = try! JSONSerialization.data(withJSONObject: payload)
        td_send(clientID, String(decoding: data, as: UTF8.self))
    }

    func query(_ method: String, _ arguments: JSONObject) async throws -> JSONObject {
        let response = await withCheckedContinuation { continuation in
            request(method, arguments) { continuation.resume(returning: $0) }
        }
        if response.text("@type") == "error" {
            throw NSError(domain: "Telegram", code: Int(response.number("code")),
                          userInfo: [NSLocalizedDescriptionKey: response.text("message")])
        }
        return response
    }

    func command(_ method: String, _ arguments: JSONObject = [:]) {
        request(method, arguments) { [weak self] response in
            if response.text("@type") == "error" {
                self?.errorMessage = response.text("message")
            }
        }
    }

    private func handle(_ json: JSONObject) {
        if let extra = json["@extra"] as? String {
            callbacks.removeValue(forKey: extra)?(json)
            return
        }
        switch json.text("@type") {
        case "updateAuthorizationState":
            handleAuth(json.object("authorization_state"))
        case "updateConnectionState":
            let state = json.object("state").text("@type")
            if state == "connectionStateReady" {
                if connectionWasInterrupted {
                    connectionWasInterrupted = false
                    reconcileOpenedChats()
                }
            } else {
                connectionWasInterrupted = true
            }
        case "updateNewChat":
            addChat(json.object("chat"))
        case "updateChatTitle":
            let id = json.number("chat_id")
            chatsByID[id]?.title = json.text("title")
            publishChats()
        case "updateChatPosition":
            let id = json.number("chat_id")
            request("getChat", ["chat_id": id]) { [weak self] raw in
                if raw.text("@type") == "chat" { self?.addChat(raw) }
            }
        case "updateChatLastMessage":
            let id = json.number("chat_id")
            if var chat = chatsByID[id] {
                let content = json.object("last_message").object("content")
                chat.lastPreview = content.object("text").text("text")
                if chat.lastPreview.isEmpty {
                    chat.lastPreview = content.text("@type").replacingOccurrences(of: "message", with: "")
                }
                chat.lastMessageID = json.object("last_message").number("id")
                if let position = json.objects("positions").first(where: {
                    $0.object("list").text("@type") == "chatListMain" || $0.object("list").text("@type") == "chatListArchive"
                }) {
                    chat.order = position.number("order")
                    chat.isArchived = position.object("list").text("@type") == "chatListArchive"
                }
                chatsByID[id] = chat
                publishChats()
            }
        case "updateChatReadInbox":
            chatsByID[json.number("chat_id")]?.unreadCount = Int(json.number("unread_count"))
            publishChats()
        case "updateChatIsMarkedAsUnread":
            chatsByID[json.number("chat_id")]?.isMarkedAsUnread = json.flag("is_marked_as_unread")
            publishChats()
        case "updateUser":
            storeUser(json.object("user"))
        case "updateNewMessage":
            let message = json.object("message")
            receive(message)
            postBackgroundNotification(for: message)
            if thread(message.number("chat_id")).hasOpened && !message.flag("is_outgoing") {
                markChatRead(message.number("chat_id"), through: message.number("id"))
            }
            vibrateIfIncoming(message)
        case "updateMessageSendSucceeded":
            removeDeliveredCopy(json)
            let message = json.object("message")
            threads[message.number("chat_id")]?.remove([json.number("old_message_id")])
            receive(message)
        case "updateMessageSendFailed":
            let failure = json.object("error")
            let reason = failure.text("message")
            errorMessage = "Telegram 傳送訊息失敗：\(reason.isEmpty ? "未知原因" : reason)"
        case "updateMessageContent", "updateMessageEdited":
            let chatID = json.number("chat_id")
            let id = json.number("message_id")
            request("getMessage", ["chat_id": chatID, "message_id": id]) { [weak self] object in
                self?.receive(object)
            }
        case "updateMessageReactions":
            threads[json.number("chat_id")]?.updateReactions(
                json.number("message_id"),
                interaction: ["reactions": json.object("reactions")]
            )
        case "updateMessageInteractionInfo":
            threads[json.number("chat_id")]?.updateReactions(
                json.number("message_id"),
                interaction: json.object("interaction_info")
            )
        case "updateDeleteMessages":
            let ids = Set(json.intIDs("message_ids"))
            threads[json.number("chat_id")]?.remove(ids)
        default: break
        }
    }

    private func handleAuth(_ state: JSONObject) {
        switch state.text("@type") {
        case "authorizationStateWaitTdlibParameters":
            guard !parametersRequested else { return }
            parametersRequested = true
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            request("setTdlibParameters", [
                "api_id": apiID, "api_hash": apiHash,
                "database_directory": root.appendingPathComponent("tdlib").path,
                "files_directory": root.appendingPathComponent("files").path,
                "database_encryption_key": KeychainAPI.databaseKey(),
                "use_message_database": true, "use_file_database": true,
                "use_chat_info_database": true, "use_secret_chats": true,
                "enable_storage_optimizer": true,
                "system_language_code": "zh-TW",
                "system_version": UIDevice.current.systemVersion,
                "device_model": UIDevice.current.model,
                "application_version": "1.0", "use_test_dc": false
            ]) { [weak self] response in
                guard let self else { return }
                if response.text("@type") == "error" {
                    let detail = response.text("message")
                    // Race with an already accepted initialization is harmless.
                    if !detail.localizedCaseInsensitiveContains("unexpected setTdlibParameters") {
                        self.parametersRequested = false
                        self.errorMessage = detail
                    }
                }
            }
        case "authorizationStateWaitPhoneNumber": authStage = .phone
        case "authorizationStateWaitCode": authStage = .code
        case "authorizationStateWaitPassword":
            authStage = .password
            passwordHint = state.text("password_hint")
        case "authorizationStateWaitEmailAddress": authStage = .email
        case "authorizationStateWaitEmailCode": authStage = .emailCode
        case "authorizationStateWaitOtherDeviceConfirmation":
            authStage = .qr
            qrLink = state.text("link")
        case "authorizationStateReady":
            let firstReady = authStage != .ready
            authStage = .ready
            if firstReady {
                MediaCache.configure(sizeMiB: 256) { self.request($0, $1) }
                DispatchQueue.global(qos: .utility).async {
                    MediaCache.prune(FileManager.default.temporaryDirectory) {
                        $0.lastPathComponent.hasPrefix("voice-") && $0.pathExtension == "wav"
                    }
                }
                reconcileUploadCopies()
                authorizedSince = Date()
                alreadyVibrated.removeAll()
                recentVibrationIDs.removeAll()
                chatSyncStatus = "正在同步 Telegram 對話與群組"
                registerPendingPushToken()
                loadContacts()
                loadChats()
            }
        case "authorizationStateLoggingOut", "authorizationStateClosed":
            authStage = .phone
            resetTelegramPushRegistration()
        default: authStage = .unknown
        }
    }

    func registerPushToken(_ token: String) {
        guard !token.isEmpty else { return }
        pushDiagnostics.apple = .tokenReceived
        currentPushToken = token
        registerPendingPushToken()
    }

    func pushTokenRegistrationFailed(_ error: NSError) {
        pushDiagnostics.apple = .failed(domain: error.domain, code: error.code)
        currentPushToken = ""
        resetTelegramPushRegistration()
    }

    private func resetTelegramPushRegistration() {
        registeredPushToken = ""
        pushRegistrationAttempt = nil
        pushDiagnostics.telegram = currentPushToken.isEmpty ? .waitingForApple : .waitingForLogin
    }

    private func registerPendingPushToken() {
        guard !currentPushToken.isEmpty else { return }
        guard authStage == .ready else {
            pushDiagnostics.telegram = .waitingForLogin
            return
        }
        guard pushRegistrationAttempt == nil, registeredPushToken != currentPushToken else { return }

        let token = currentPushToken
        let attempt = UUID()
        let client = clientID
        let sandbox = Bundle.main.object(forInfoDictionaryKey: "TelegramAPNsIsSandbox") as? Bool ?? false
        registeredPushToken = ""
        pushRegistrationAttempt = attempt
        pushDiagnostics.telegram = .waiting
        request("registerDevice", [
            "device_token": [
                "@type": "deviceTokenApplePush",
                "device_token": token,
                "is_app_sandbox": sandbox
            ] as JSONObject,
            "other_user_ids": [] as [Int64]
        ]) { [weak self] result in
            guard let self, self.pushRegistrationAttempt == attempt else { return }
            self.pushRegistrationAttempt = nil
            guard self.clientID == client, self.authStage == .ready else { return }
            // APNs may refresh its token while a Telegram request is pending.
            let accepted = result.text("@type") == "pushReceiverId" && result.number("id") != 0
            if accepted { self.registeredPushToken = token }
            guard self.currentPushToken == token else {
                self.registerPendingPushToken()
                return
            }
            switch result.text("@type") {
            case "pushReceiverId" where accepted: self.pushDiagnostics.telegram = .accepted(sandbox: sandbox)
            case "error": self.pushDiagnostics.telegram = .failed(code: result.number("code"), reason: result.text("message"))
            default: self.pushDiagnostics.telegram = .unexpectedReply
            }
        }
    }

    func processPush(_ userInfo: JSONObject, completion: @escaping (Bool) -> Void) {
        if clientID == 0 { start() }
        guard clientID != 0, let data = try? JSONSerialization.data(withJSONObject: userInfo) else {
            completion(false)
            return
        }
        request("processPushNotification", [
            "payload": String(decoding: data, as: UTF8.self)
        ]) { response in
            completion(response.text("@type") != "error")
        }
    }

    func phone(_ phone: String) {
        command("setAuthenticationPhoneNumber", ["phone_number": phone, "settings": [
            "@type": "phoneNumberAuthenticationSettings", "allow_flash_call": false,
            "allow_missed_call": false, "is_current_phone_number": false,
            "allow_sms_retriever_api": false
        ]])
    }

    func code(_ code: String) { command("checkAuthenticationCode", ["code": code]) }
    func password(_ password: String) { command("checkAuthenticationPassword", ["password": password]) }
    func email(_ email: String) { command("setAuthenticationEmailAddress", ["email_address": email]) }
    func emailCode(_ code: String) {
        command("checkAuthenticationEmailCode", ["code": ["@type": "emailAddressAuthenticationCode", "code": code]])
    }
    func startQR() { command("requestQrCodeAuthentication", ["other_user_ids": []]) }
    func logOut() { command("logOut") }

    func loadChats() {
        guard authStage == .ready, !loadingChats else { return }
        loadingChats = true
        moreChatsAvailable = true
        chatSyncStatus = "正在同步 Telegram 對話與群組"
        chatListLimit = max(100, chatsByID.count)
        let list: JSONObject = ["@type": archived ? "chatListArchive" : "chatListMain"]
        syncNextChatPage(in: list)
    }

    // TDLib loads an amount selected by the library. One loadChats call does
    // not mean the full chat history is available; keep fetching until 404.
    private func syncNextChatPage(in list: JSONObject) {
        request("loadChats", ["chat_list": list, "limit": 100]) { [weak self] outcome in
            guard let self else { return }
            self.request("getChats", ["chat_list": list, "limit": self.chatListLimit]) { [weak self] snapshot in
                guard let self else { return }
                self.hasLoadedChatList = true
                for id in snapshot.intIDs("chat_ids") where self.chatsByID[id] == nil {
                    self.request("getChat", ["chat_id": id]) { [weak self] chat in
                        if chat.text("@type") == "chat" { self?.addChat(chat) }
                    }
                }

                if outcome.text("@type") == "ok" {
                    self.chatListLimit += 100
                    self.syncNextChatPage(in: list)
                } else {
                    self.loadingChats = false
                    let finished = outcome.number("code") == 404
                    self.moreChatsAvailable = !finished
                    self.chatSyncStatus = finished
                        ? "聊天同步完成，已載入 \(self.chatsByID.count) 個對話"
                        : "同步暫時中斷，可按重新同步"
                    if !finished && outcome.text("@type") == "error" {
                        self.errorMessage = outcome.text("message")
                    }
                }
            }
        }
    }

    func loadMoreChats() {
        // Initial sync already walks every chat page. While it runs, UIKit
        // can browse the rows received so far without firing duplicate loads.
        guard !loadingChats && moreChatsAvailable else { return }
        loadChats()
    }

    func toggleArchive() {
        chatListLimit = 100
        moreChatsAvailable = true
        archived.toggle()
        publishChats()
        loadChats()
    }

    private func addChat(_ raw: JSONObject) {
        if raw.number("id") == 0 { return }
        let chat = TelegramChat(raw)
        chatsByID[chat.id] = chat
        publishChats()
    }

    private func publishChats() {
        chats = chatsByID.values
            .filter { $0.isArchived == archived && $0.order > 0 }
            .sorted { $0.order == $1.order ? $0.id > $1.id : $0.order > $1.order }
        if !chats.isEmpty {
            chatSyncStatus = "已同步 \(chats.count) 個對話"
        }
    }


    func loadContacts() {
        request("getContacts") { [weak self] response in
            let ids = response.intIDs("user_ids")
            for userID in ids {
                self?.request("getUser", ["user_id": userID]) { [weak self] user in
                    guard let self, user.text("@type") == "user" else { return }
                    self.storeUser(user)
                    let name = self.users[userID] ?? "使用者 \(userID)"
                    if !self.contacts.contains(where: { $0.id == userID }) {
                        self.contacts.append(TelegramContact(id: userID, name: name))
                        self.contacts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    }
                }
            }
        }
    }

    func createPrivateChat(userID: Int64, completion: @escaping (Int64?) -> Void) {
        request("createPrivateChat", ["user_id": userID, "force": false]) { [weak self] response in
            guard response.text("@type") == "chat" else {
                self?.errorMessage = response.text("message")
                completion(nil)
                return
            }
            self?.addChat(response)
            completion(response.number("id"))
        }
    }

    func findUsername(_ input: String, completion: @escaping (Int64?) -> Void) {
        let username = input.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        request("searchPublicChat", ["username": username]) { [weak self] response in
            guard response.text("@type") == "chat" else {
                self?.errorMessage = response.text("message")
                completion(nil)
                return
            }
            self?.addChat(response)
            completion(response.number("id"))
        }
    }

    func chatTitle(_ id: Int64) -> String { chatsByID[id]?.title ?? "聊天室" }
    func chatType(_ id: Int64) -> String { chatsByID[id]?.type ?? "" }

    private func storeUser(_ raw: JSONObject) {
        let id = raw.number("id")
        if id == 0 { return }
        let name = [raw.text("first_name"), raw.text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
        users[id] = name.isEmpty ? "使用者 \(id)" : name
        for thread in threads.values {
            var copy = thread.messages
            for index in copy.indices where copy[index].sender == "使用者 \(id)" {
                copy[index].sender = users[id]!
            }
            if thread.messages != copy { thread.messages = copy }
        }
    }

    private func loadSender(_ raw: JSONObject) {
        let sender = raw.object("sender_id")
        guard sender.text("@type") == "messageSenderUser" else { return }
        let userID = sender.number("user_id")
        if users[userID] != nil || requestedUsers.contains(userID) { return }
        requestedUsers.insert(userID)
        request("getUser", ["user_id": userID]) { [weak self] user in
            if user.text("@type") == "user" { self?.storeUser(user) }
        }
    }

    func thread(_ id: Int64) -> MessageThread {
        if let existing = threads[id] { return existing }
        let fresh = MessageThread(chatID: id)
        threads[id] = fresh
        return fresh
    }

    func open(_ id: Int64) {
        visibleChatID = id
        lastChatTap = .distantPast
        notificationTap.prepare()
        let model = thread(id)
        if !model.hasOpened {
            model.hasOpened = true
            command("openChat", ["chat_id": id])
        }
        markChatRead(id)
        if !model.isInitialized {
            model.isInitialized = true
            history(id, before: 0)
        } else {
            reconcileRecentMessages(id)
        }
    }

    func close(_ id: Int64) {
        if visibleChatID == id { visibleChatID = nil }
        let model = thread(id)
        if model.hasOpened {
            markChatRead(id)
            model.hasOpened = false
            command("closeChat", ["chat_id": id])
        }
    }

    /// Opening a chat must clear both the server's unread count and the
    /// explicit "mark as unread" flag, including when returning to a cached
    /// timeline without fetching a first page again.
    private func markChatRead(_ id: Int64, through messageID: Int64 = 0) {
        guard id != 0 else { return }
        if chatsByID[id]?.isMarkedAsUnread == true {
            request("toggleChatIsMarkedAsUnread",
                    ["chat_id": id, "is_marked_as_unread": false]) { [weak self] result in
                if result.text("@type") == "error" {
                    self?.errorMessage = result.text("message")
                } else {
                    self?.chatsByID[id]?.isMarkedAsUnread = false
                    self?.publishChats()
                }
            }
        }
        let latest = max(messageID,
                         chatsByID[id]?.lastMessageID ?? 0,
                         threads[id]?.messages.last?.id ?? 0)
        guard latest > 0 else { return }
        request("viewMessages", ["chat_id": id, "message_ids": [latest],
                                 "force_read": true]) { [weak self] response in
            if response.text("@type") == "error" {
                self?.errorMessage = response.text("message")
            } else {
                self?.chatsByID[id]?.unreadCount = 0
                self?.publishChats()
            }
        }
    }

    // Reconcile against the server after a network interruption, app resume,
    // or reopening a cached conversation. Page backwards until reaching the
    // previously displayed newest message, so a burst of missed updates is
    // restored instead of fetching only the most recent screenful.
    private func reconcileOpenedChats() {
        guard authStage == .ready else { return }
        for (id, model) in threads where model.hasOpened {
            reconcileRecentMessages(id)
        }
    }

    private func reconcileRecentMessages(_ id: Int64) {
        guard authStage == .ready, !reconciliationInProgress.contains(id) else { return }
        let model = thread(id)
        guard !model.loading else { return }
        reconciliationInProgress.insert(id)
        let previousNewest = model.messages.last?.id ?? 0

        func fetch(before: Int64, remainingPages: Int) {
            request("getChatHistory", [
                "chat_id": id, "from_message_id": before,
                "offset": 0, "limit": 100, "only_local": false
            ]) { [weak self] result in
                guard let self else { return }
                let raw = result.objects("messages")
                if result.text("@type") == "error" {
                    self.reconciliationInProgress.remove(id)
                    return
                }
                raw.forEach { self.loadSender($0) }
                model.merge(raw.map {
                    TelegramMessage($0, users: self.users, chats: self.chatsByID)
                })
                if before == 0 && model.hasOpened {
                    if previousNewest != 0, self.visibleChatID == id,
                       let recent = raw.first(where: {
                           $0.number("id") > previousNewest && !$0.flag("is_outgoing") &&
                           $0.number("date") >= Int64(Date().timeIntervalSince1970) - 5
                       }) {
                        self.vibrateIfIncoming(recent)
                    }
                    self.markChatRead(id)
                }
                let reachedExisting = previousNewest == 0 ||
                    raw.contains(where: { $0.number("id") == previousNewest }) ||
                    raw.contains(where: { $0.number("id") < previousNewest })
                if reachedExisting || raw.isEmpty || remainingPages <= 1 {
                    self.reconciliationInProgress.remove(id)
                } else if let oldest = raw.last?.number("id"), oldest != before {
                    fetch(before: oldest, remainingPages: remainingPages - 1)
                } else {
                    self.reconciliationInProgress.remove(id)
                }
            }
        }
        fetch(before: 0, remainingPages: 10)
    }

    func older(_ id: Int64) {
        let model = thread(id)
        guard !model.loading && model.hasMore else { return }
        history(id, before: model.messages.first?.id ?? 0)
    }

    private func history(_ id: Int64, before: Int64) {
        let model = thread(id)
        if model.loading { return }
        model.loading = true
        request("getChatHistory", [
            "chat_id": id, "from_message_id": before,
            "offset": 0, "limit": 75, "only_local": false
        ]) { [weak self] result in
            guard let self else { return }
            let raw = result.objects("messages")
            raw.forEach { self.loadSender($0) }
            let page = raw.map { TelegramMessage($0, users: self.users, chats: self.chatsByID) }
            let priorOldest = model.messages.first?.id
            model.merge(page)
            model.loading = false
            if result.text("@type") == "error" {
                // Keep the timeline eligible for a fresh fetch after reconnect.
                model.isInitialized = false
                return
            }
            if raw.isEmpty {
                model.hasMore = false
            }
            model.paginationStallCount = (before > 0 && priorOldest == model.messages.first?.id)
                ? model.paginationStallCount + 1 : 0
            if before == 0, model.hasOpened {
                self.markChatRead(id)
            }
        }
    }

    // Only real-time incoming updates can trigger this. getChatHistory / cached
    // messages and outgoing sends intentionally never call this method.
    private func vibrateIfIncoming(_ message: JSONObject) {
        guard foregroundVibrationEnabled,
              chatVibrationEnabled(message.number("chat_id")),
              UIApplication.shared.applicationState == .active,
              !message.flag("is_outgoing"),
              message.number("date") >= Int64(authorizedSince.timeIntervalSince1970) - 2
        else { return }

        let key = "\(message.number("chat_id")):\(message.number("id"))"
        guard !alreadyVibrated.contains(key) else { return }
        alreadyVibrated.insert(key)
        recentVibrationIDs.append(key)
        if recentVibrationIDs.count > 240 {
            alreadyVibrated.remove(recentVibrationIDs.removeFirst())
        }

        let now = Date()
        if visibleChatID == message.number("chat_id") {
            guard now.timeIntervalSince(lastChatTap) >= 0.7 else { return }
            lastChatTap = now
            playChatTap()
        } else {
            guard now.timeIntervalSince(lastOtherChatVibration) >= 0.7 else { return }
            lastOtherChatVibration = now
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    private func playChatTap() {
        if CHHapticEngine.capabilitiesForHardware().supportsHaptics {
            do {
                if tapEngine == nil {
                    let engine = try CHHapticEngine()
                    engine.playsHapticsOnly = true
                    engine.isAutoShutdownEnabled = true
                    tapEngine = engine
                }
                if let engine = tapEngine {
                    try engine.start()
                    let event = CHHapticEvent(eventType: .hapticTransient, parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.85)
                    ], relativeTime: 0)
                    let pattern = try CHHapticPattern(events: [event], parameters: [])
                    try engine.makePlayer(with: pattern).start(atTime: CHHapticTimeImmediate)
                    return
                }
            } catch {
                tapEngine = nil
            }
        }
        notificationTap.impactOccurred()
    }

    func toggleForegroundVibration() {
        foregroundVibrationEnabled.toggle()
        if foregroundVibrationEnabled { playChatTap() }
    }

    private func receive(_ raw: JSONObject) {
        if raw.number("id") == 0 { return }
        loadSender(raw)
        let message = TelegramMessage(raw, users: users, chats: chatsByID)
        thread(message.chatID).merge([message])
    }

    /// Keep the existing reminder for updates the app receives while it has
    /// execution time outside the foreground. This is not proof of APNs delivery.
    private func postBackgroundNotification(for raw: JSONObject) {
        guard UIApplication.shared.applicationState != .active,
              !raw.flag("is_outgoing") else { return }

        let chatID = raw.number("chat_id")
        let chatTitle = chatsByID[chatID]?.title ?? "Telegram"
        let content = raw.object("content")
        var body = content.object("text").text("text")
        if body.isEmpty {
            body = content.text("@type").replacingOccurrences(of: "message", with: "")
        }
        if body.isEmpty { body = "收到一則新訊息" }

        let notification = UNMutableNotificationContent()
        notification.title = chatTitle
        notification.body = body
        notification.sound = .default
        notification.badge = NSNumber(value: max(1, chatsByID[chatID]?.unreadCount ?? 1))
        notification.userInfo = ["chat_id": chatID, "message_id": raw.number("id")]
        let identifier = "accessigram-\(chatID)-\(raw.number("id"))"
        let scheduledAt = Date()
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: notification, trigger: nil)
        ) { [weak self] error in
            guard error == nil else { return }
            Task { @MainActor [weak self] in
                guard let self, scheduledAt > (self.pushDiagnostics.lastLocalMessageAlert ?? .distantPast) else { return }
                UserDefaults.standard.set(scheduledAt, forKey: PushNotificationDiagnostics.lastLocalMessageAlertKey)
                self.pushDiagnostics.lastLocalMessageAlert = scheduledAt
            }
        }
    }

    func sendText(chatID: Int64, text: String, replyID: Int64 = 0) {
        var args: JSONObject = [
            "chat_id": chatID,
            "input_message_content": [
                "@type": "inputMessageText",
                "text": ["@type": "formattedText", "text": text, "entities": []],
                "clear_draft": true, "disable_web_page_preview": false
            ] as JSONObject
        ]
        if replyID > 0 {
            args["reply_to"] = ["@type": "inputMessageReplyToMessage", "message_id": replyID]
        }
        command("sendMessage", args)
    }

    // TDLib >= 1.8.65 expects inputPhoto/inputVideo/inputVoiceNote/
    // inputDocument containing inputFileLocal, not a raw inputFileLocal
    // directly at the inputMessageContent level.
    private var uploadCopies = UserDefaults.standard.dictionary(forKey: "uploadCopies") as? [String: String] ?? [:]

    private func trackCopy(_ url: URL, response: JSONObject) {
        guard url.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/") else { return }
        if response.object("sending_state").isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let key = "\(response.number("chat_id"))/\(response.number("id"))"
        uploadCopies[key] = url.path
        UserDefaults.standard.set(uploadCopies, forKey: "uploadCopies")
    }

    private func removeDeliveredCopy(_ update: JSONObject) {
        let key = "\(update.object("message").number("chat_id"))/\(update.number("old_message_id"))"
        discardUploadCopy(key)
    }

    private func reconcileUploadCopies() {
        for key in uploadCopies.keys {
            let ids = key.split(separator: "/").compactMap { Int64($0) }
            guard ids.count == 2 else { continue }
            request("getMessageLocally", ["chat_id": ids[0], "message_id": ids[1]]) { result in
                if result.number("code") == 404 ||
                    (result.text("@type") == "message" && result.object("sending_state").isEmpty) {
                    self.discardUploadCopy(key)
                }
            }
        }
    }

    private func discardUploadCopy(_ key: String) {
        guard let path = uploadCopies.removeValue(forKey: key) else { return }
        try? FileManager.default.removeItem(atPath: path)
        UserDefaults.standard.set(uploadCopies, forKey: "uploadCopies")
    }

    func sendMedia(chatID: Int64, fileURL: URL, kind: String,
                   caption: String = "", duration: Int = 0) {
        let path = fileURL.path
        guard FileManager.default.isReadableFile(atPath: path) else {
            errorMessage = "找不到可傳送的檔案：\(fileURL.lastPathComponent)"
            return
        }

        let file: JSONObject = ["@type": "inputFileLocal", "path": path]
        let text: JSONObject = ["@type": "formattedText", "text": caption, "entities": []]
        let payload: JSONObject

        switch kind {
        case "photo":
            payload = [
                "@type": "inputMessagePhoto",
                "photo": [
                    "@type": "inputPhoto",
                    "photo": file,
                    "added_sticker_file_ids": [],
                    "width": 0, "height": 0
                ] as JSONObject,
                "caption": text,
                "show_caption_above_media": false,
                "has_spoiler": false
            ]
        case "video":
            payload = VideoMessage.content(path: path, caption: text, duration: duration)
        case "voice":
            payload = [
                "@type": "inputMessageVoiceNote",
                "voice_note": [
                    "@type": "inputVoiceNote",
                    "voice_note": file, "duration": duration, "waveform": ""
                ] as JSONObject,
                "caption": text
            ]
        case "audio":
            payload = [
                "@type": "inputMessageAudio",
                "audio": [
                    "@type": "inputAudio",
                    "audio": file, "duration": duration, "title": "", "performer": ""
                ] as JSONObject,
                "caption": text
            ]
        default:
            payload = [
                "@type": "inputMessageDocument",
                "document": [
                    "@type": "inputDocument",
                    "document": file, "disable_content_type_detection": true
                ] as JSONObject,
                "caption": text
            ]
        }

        request("sendMessage", [
            "chat_id": chatID, "input_message_content": payload
        ]) { [weak self] response in
            guard let self else { return }
            if response.text("@type") == "error" {
                let reason = response.text("message")
                if kind == "voice", fileURL.pathExtension.lowercased() == "m4a",
                   reason.localizedCaseInsensitiveContains("voice") ||
                   reason.localizedCaseInsensitiveContains("audio") {
                    // AAC/M4A can be sent as ordinary audio when TDLib rejects it
                    // as a voice-note bubble. The file itself is still delivered.
                    self.sendMedia(chatID: chatID, fileURL: fileURL,
                                   kind: "audio", caption: caption, duration: duration)
                } else {
                    self.errorMessage = "附件傳送失敗：\(reason)"
                }
            } else if response.text("@type") == "message" {
                self.trackCopy(fileURL, response: response)
                UIAccessibility.post(notification: .announcement,
                                     argument: "已提交附件，正在傳送")
            }
        }
    }

    func download(_ fileID: Int, completion: @escaping (URL?) -> Void) {
        request("downloadFile", ["file_id": fileID, "priority": 16,
                                 "offset": 0, "limit": 0, "synchronous": true]) { response in
            let path = response.object("local").text("path")
            completion(path.isEmpty ? nil : URL(fileURLWithPath: path))
        }
    }

    /// Ask TDLib which reactions the particular message permits. Bots and
    /// restricted chats often allow none, so never offer a hard-coded palette.
    func availableReactions(for message: TelegramMessage,
                            completion: @escaping ([String]) -> Void) {
        request("getMessageAvailableReactions", [
            "chat_id": message.chatID,
            "message_id": message.id,
            "row_size": 8
        ]) { response in
            if response.text("@type") == "error" {
                completion([])
                return
            }
            let offered = response.objects("top_reactions")
                + response.objects("recent_reactions")
                + response.objects("popular_reactions")
            var seen = Set<String>()
            let chosen = message.reactions.filter(\.isChosen).map(\.emoji)
            let emojis = (chosen + offered.compactMap { item -> String? in
                let type = item.object("type")
                return type.text("@type") == "reactionTypeEmoji" && !item.flag("is_premium")
                    ? type.text("emoji") : nil
            }).filter { !$0.isEmpty && seen.insert($0).inserted }
            completion(emojis)
        }
    }

    func react(_ message: TelegramMessage, emoji: String) {
        let chosen = thread(message.chatID).messages
            .first(where: { $0.id == message.id })?.reactions
            .contains(where: { $0.emoji == emoji && $0.isChosen }) ?? false
        let method = chosen ? "removeMessageReaction" : "addMessageReaction"
        var arguments: JSONObject = [
            "chat_id": message.chatID, "message_id": message.id,
            "reaction_type": ["@type": "reactionTypeEmoji", "emoji": emoji]
        ]
        if !chosen {
            arguments["is_big"] = false
            arguments["update_recent_reactions"] = true
        }
        request(method, arguments) { [weak self] response in
            guard let self else { return }
            if response.text("@type") == "error" {
                let reason = response.text("message")
                self.errorMessage = "表情回應失敗：\(reason)"
                UIAccessibility.post(notification: .announcement,
                                     argument: "無法回應 \(emoji)：\(reason)")
                return
            }
            UIAccessibility.post(notification: .announcement,
                                 argument: chosen ? "已取消 \(emoji) 回應" : "已回應 \(emoji)")
            self.request("getMessage", [
                "chat_id": message.chatID, "message_id": message.id
            ]) { [weak self] updated in
                if updated.text("@type") == "message" { self?.receive(updated) }
            }
        }
    }

    func delete(_ message: TelegramMessage) {
        command("deleteMessages", ["chat_id": message.chatID, "message_ids": [message.id], "revoke": true])
    }

    func edit(_ message: TelegramMessage, newText: String) {
        command("editMessageText", [
            "chat_id": message.chatID, "message_id": message.id,
            "input_message_content": ["@type": "inputMessageText",
                                      "text": ["@type": "formattedText", "text": newText, "entities": []]]
        ])
    }

    func forward(_ message: TelegramMessage, to targetID: Int64,
                 completion: @escaping (Bool, String) -> Void) {
        Task {
            do {
                let result = try await query("forwardMessages", [
                    "chat_id": targetID, "from_chat_id": message.chatID,
                    "message_ids": [message.id], "send_copy": false, "remove_caption": false
                ])
                guard let forwarded = result.objects("messages").first,
                      forwarded.number("id") != 0 else {
                    completion(false, "Telegram 未接受這則訊息的轉寄。")
                    return
                }
                completion(true, "")
            } catch {
                completion(false, error.localizedDescription)
            }
        }
    }

    /// Search the actual chat history, not just the currently displayed page.
    /// Multiple server-side queries bridge Traditional and Simplified Chinese.
    func searchChatMessages(chatID: Int64, query: String,
                            completion: @escaping ([TelegramMessage]) -> Void) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion([]); return }

        let simplified = trimmed.applyingTransform(
            StringTransform(rawValue: "Traditional-Simplified"), reverse: false
        ) ?? trimmed
        let traditional = trimmed.applyingTransform(
            StringTransform(rawValue: "Simplified-Traditional"), reverse: false
        ) ?? trimmed
        var seenQueries = Set<String>()
        let queries = [trimmed, simplified, traditional]
            .filter { seenQueries.insert($0).inserted }
        var results: [Int64: TelegramMessage] = [:]
        var remaining = queries.count

        func fetchPage(_ term: String, before: Int64, page: Int) {
            request("searchChatMessages", [
                "chat_id": chatID, "query": term,
                "from_message_id": before,
                "offset": 0, "limit": 100
            ]) { [weak self] response in
                guard let self else { return }
                let raw = response.objects("messages")
                for item in raw {
                    self.loadSender(item)
                    let message = TelegramMessage(item, users: self.users, chats: self.chatsByID)
                    results[message.id] = message
                }
                let next = response.number("next_from_message_id")
                if page < 5, next > 0, next != before, !raw.isEmpty {
                    fetchPage(term, before: next, page: page + 1)
                } else {
                    remaining -= 1
                    if remaining == 0 {
                        completion(results.values.sorted { $0.id > $1.id })
                    }
                }
            }
        }
        for term in queries { fetchPage(term, before: 0, page: 0) }
    }

    func revealSearchResult(_ message: TelegramMessage) {
        let model = thread(message.chatID)
        request("getChatHistory", [
            "chat_id": message.chatID,
            "from_message_id": message.id,
            "offset": -20, "limit": 50, "only_local": false
        ]) { [weak self] response in
            guard let self else { return }
            let raw = response.objects("messages")
            raw.forEach { self.loadSender($0) }
            model.merge(raw.map {
                TelegramMessage($0, users: self.users, chats: self.chatsByID)
            })
            if !model.messages.contains(where: { $0.id == message.id }) {
                model.merge([message])
            }
            model.focusMessageID = message.id
        }
    }

    func setPinned(chatID: Int64, value: Bool) {
        command("toggleChatIsPinned", ["chat_list": ["@type": archived ? "chatListArchive" : "chatListMain"],
                                       "chat_id": chatID, "is_pinned": value])
    }

    func archiveChat(chatID: Int64, value: Bool) {
        command("addChatToList", ["chat_id": chatID,
                                 "chat_list": ["@type": value ? "chatListArchive" : "chatListMain"]])
    }

    func markUnread(chatID: Int64) {
        command("toggleChatIsMarkedAsUnread", ["chat_id": chatID, "is_marked_as_unread": true])
    }

    func deleteChat(chatID: Int64, forEveryone: Bool) {
        request("deleteChatHistory", [
            "chat_id": chatID,
            "remove_from_chat_list": true,
            "revoke": forEveryone
        ]) { [weak self] result in
            if result.text("@type") == "error" {
                self?.errorMessage = "刪除對話失敗：" + result.text("message")
            } else {
                self?.removeLocalConversation(chatID)
            }
        }
    }

    func leaveConversation(chatID: Int64) {
        request("leaveChat", ["chat_id": chatID]) { [weak self] result in
            guard let self else { return }
            if result.text("@type") == "error" {
                self.errorMessage = "離開群組或頻道失敗：" + result.text("message")
                return
            }
            self.removeLocalConversation(chatID)
        }
    }

    private func removeLocalConversation(_ chatID: Int64) {
        chatsByID.removeValue(forKey: chatID)
        threads.removeValue(forKey: chatID)
        searchResults.removeAll { $0.id == chatID }
        publishChats()
    }

    func search(_ query: String) {
        if query.isEmpty { searchResults = []; return }
        request("searchChatsOnServer", ["query": query, "limit": 30]) { [weak self] result in
            guard let self else { return }
            let ids = result.intIDs("chat_ids")
            self.searchResults = ids.compactMap { self.chatsByID[$0] }
            for id in ids where self.chatsByID[id] == nil {
                self.request("getChat", ["chat_id": id]) { [weak self] object in
                    if object.text("@type") == "chat" {
                        self?.addChat(object)
                        if let chat = self?.chatsByID[id] {
                            self?.searchResults.append(chat)
                        }
                    }
                }
            }
        }
    }

    /// BotFather /setcommands live in userFullInfo.bot_info.commands, not
    /// in replyMarkup inline/reply keyboard buttons attached to messages.
    func botSlashCommands(chatID: Int64,
                          completion: @escaping ([BotSlashCommand]) -> Void) {
        request("getChat", ["chat_id": chatID]) { [weak self] chat in
            guard let self else { return }
            if chat.text("@type") == "error" {
                self.errorMessage = "無法查詢機器人指令：" + chat.text("message")
                completion([])
                return
            }
            let type = chat.object("type")
            switch type.text("@type") {
            case "chatTypePrivate":
                let userID = type.number("user_id")
                self.request("getUserFullInfo", ["user_id": userID]) { result in
                    if result.text("@type") == "error" {
                        self.errorMessage = "無法讀取機器人指令：" + result.text("message")
                    }
                    let info = result.object("bot_info")
                    let commands = info.objects("commands")
                    completion(commands.compactMap { raw in
                        let name = raw.text("command").trimmingCharacters(in: .whitespaces)
                        return name.isEmpty ? nil : BotSlashCommand(
                            command: name, description: raw.text("description")
                        )
                    })
                }
            case "chatTypeBasicGroup", "chatTypeSupergroup":
                let method = type.text("@type") == "chatTypeBasicGroup"
                    ? "getBasicGroupFullInfo" : "getSupergroupFullInfo"
                let key = type.text("@type") == "chatTypeBasicGroup"
                    ? "basic_group_id" : "supergroup_id"
                self.request(method, [key: type.number(key)]) { result in
                    if result.text("@type") == "error" {
                        self.errorMessage = "無法讀取群組機器人指令：" + result.text("message")
                    }
                    let commands = result.objects("bot_commands")
                        .flatMap { $0.objects("commands") }
                    var seen = Set<String>()
                    completion(commands.compactMap { raw in
                        let name = raw.text("command")
                        guard !name.isEmpty, seen.insert(name).inserted else { return nil }
                        return BotSlashCommand(command: name,
                                               description: raw.text("description"))
                    })
                }
            default:
                completion([])
            }
        }
    }

    func botAction(_ button: BotButton, message: TelegramMessage) {
        switch button.kind {
        case "inlineKeyboardButtonTypeUrl":
            if let url = URL(string: button.value) { openLink(url) }
        case "inlineKeyboardButtonTypeCallback":
            request("getCallbackQueryAnswer", [
                "chat_id": message.chatID, "message_id": message.id,
                "payload": ["@type": "callbackQueryPayloadData", "data": button.value]
            ]) { response in
                if !response.text("text").isEmpty {
                    UIAccessibility.post(notification: .announcement, argument: response.text("text"))
                }
                if !response.text("url").isEmpty, let url = URL(string: response.text("url")) { self.openLink(url) }
            }
        default:
            if !button.title.isEmpty { sendText(chatID: message.chatID, text: button.title) }
        }
    }

    func translate(_ message: TelegramMessage) {
        let content = message.body
        Task {
            do {
                let translated = try await GoogleTranslate.translate(content)
                thread(message.chatID).setTranslation(message.id, translated: translated)
                UIAccessibility.post(notification: .announcement, argument: translated)
            } catch {
                UIAccessibility.post(notification: .announcement, argument: "翻譯失敗：\(error.localizedDescription)")
            }
        }
    }
}
