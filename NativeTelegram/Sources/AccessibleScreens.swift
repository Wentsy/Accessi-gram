import UIKit
import SwiftUI
import Combine

/// UIKit-owned navigation, chat list, settings and contacts. Every visible row is
/// a single explicitly labeled VoiceOver element, instead of depending on
/// SwiftUI List/Form synthesizing nested accessibility children.
struct NativeConversationsView: UIViewControllerRepresentable {
    @ObservedObject var service: TelegramService

    func makeUIViewController(context: Context) -> UINavigationController {
        let screen = AccessibleConversationsController(service: service)
        return UINavigationController(rootViewController: screen)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
}

final class AccessibleChatCell: UITableViewCell {
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .subtitle, reuseIdentifier: reuseIdentifier)
        textLabel?.font = .preferredFont(forTextStyle: .headline)
        textLabel?.adjustsFontForContentSizeCategory = true
        detailTextLabel?.font = .preferredFont(forTextStyle: .subheadline)
        detailTextLabel?.adjustsFontForContentSizeCategory = true
        detailTextLabel?.numberOfLines = 2
        accessoryType = .disclosureIndicator
        isAccessibilityElement = true
        accessibilityLanguage = "zh-TW"
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("Use init(style:reuseIdentifier:)") }

    func display(_ chat: TelegramChat, service: TelegramService,
                 onRemove: @escaping () -> Void) {
        textLabel?.text = chat.title
        detailTextLabel?.text = chat.lastPreview
        accessibilityLabel = chat.spoken
        accessibilityHint = "點兩下開啟對話，上下滑動可選擇聊天操作"
        accessibilityLanguage = "zh-TW"
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "標記未讀") { _ in
                service.markUnread(chatID: chat.id)
                return true
            },
            UIAccessibilityCustomAction(name: chat.isPinned ? "取消置頂" : "置頂") { _ in
                service.setPinned(chatID: chat.id, value: !chat.isPinned)
                return true
            },
            UIAccessibilityCustomAction(name: chat.isArchived ? "移回聊天" : "封存") { _ in
                service.archiveChat(chatID: chat.id, value: !chat.isArchived)
                return true
            },
            UIAccessibilityCustomAction(name: service.chatVibrationEnabled(chat.id) ? "關閉此聊天室震動" : "開啟此聊天室震動") { [weak self] _ in
                service.toggleChatVibration(chat.id)
                self?.display(chat, service: service, onRemove: onRemove)
                return true
            },
            UIAccessibilityCustomAction(name: chat.removalTitle) { _ in
                onRemove()
                return true
            }
        ]
    }
}

@MainActor
final class AccessibleConversationsController: UIViewController, UITableViewDelegate, UISearchResultsUpdating {
    private let service: TelegramService
    private let table = UITableView(frame: .zero, style: .plain)
    private let search = UISearchController(searchResultsController: nil)
    private var dataSource: UITableViewDiffableDataSource<Int, Int64>!
    private var subscriptions = Set<AnyCancellable>()
    private var visibleChats: [TelegramChat] = []
    private var byID: [Int64: TelegramChat] = [:]
    private var searchQuery = ""
    private let statusLabel = UILabel()
    private let refresh = UIRefreshControl()

    init(service: TelegramService) {
        self.service = service
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("Use init(service:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self
        table.register(AccessibleChatCell.self, forCellReuseIdentifier: "chat")
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 72
        table.keyboardDismissMode = .onDrag
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        dataSource = UITableViewDiffableDataSource<Int, Int64>(tableView: table) { [weak self] table, path, chatID in
            let cell = table.dequeueReusableCell(withIdentifier: "chat", for: path) as! AccessibleChatCell
            if let self, let chat = self.byID[chatID] {
                cell.display(chat, service: self.service) { [weak self] in
                    self?.presentRemoval(for: chatID)
                }
            }
            return cell
        }
        table.dataSource = dataSource

        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.textColor = .secondaryLabel
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.isAccessibilityElement = true
        statusLabel.accessibilityLanguage = "zh-TW"

        refresh.addTarget(self, action: #selector(refreshChats), for: .valueChanged)
        refresh.accessibilityLabel = "重新同步聊天"
        table.refreshControl = refresh

        search.searchResultsUpdater = self
        search.searchBar.placeholder = "搜尋聊天室、群組或頻道"
        search.searchBar.accessibilityLanguage = "zh-TW"
        search.obscuresBackgroundDuringPresentation = false
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true

        service.$pendingChatLink.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.consumeChatLink() }
            .store(in: &subscriptions)
        configureToolbar()
        service.$chats.combineLatest(service.$searchResults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.refreshRows() }
            .store(in: &subscriptions)
        service.$chatSyncStatus.combineLatest(service.$loadingChats)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.updateStatus() }
            .store(in: &subscriptions)
        service.$archived.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.configureToolbar()
                self?.refreshRows()
            }
            .store(in: &subscriptions)
        updateStatus()
        refreshRows()
        if service.chats.isEmpty { service.loadChats() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        consumeChatLink()
    }

    private func consumeChatLink() {
        guard navigationController?.viewIfLoaded?.window != nil,
              let url = service.pendingChatLink else { return }
        service.pendingChatLink = nil
        Task {
            do {
                let link = try await service.query("getInternalLinkType", ["link": url.absoluteString])
                switch link.text("@type") {
                case "internalLinkTypeChatInvite":
                    let args: JSONObject = ["invite_link": link.text("invite_link")]
                    let info = try await service.query("checkChatInviteLink", args)
                    let id = info.number("chat_id")
                    if id != 0, (try? await isCurrentMember(of: id)) == true {
                        openLinkedChat(id)
                    } else {
                        confirmJoin(title: info.text("title"), approval: info.flag("creates_join_request"),
                                    method: "joinChatByInviteLink", arguments: args, chatID: id)
                    }
                case "internalLinkTypePublicChat":
                    let chat = try await service.query("searchPublicChat", ["username": link.text("chat_username")])
                    let id = chat.number("id")
                    let type = chat.object("type")
                    if type.text("@type") == "chatTypeSupergroup" {
                        let group = try await service.query("getSupergroup", ["supergroup_id": type.number("supergroup_id")])
                        let status = group.object("status")
                        if status.text("@type") == "chatMemberStatusLeft" ||
                            (status.text("@type") == "chatMemberStatusRestricted" && !status.flag("is_member")) {
                            confirmJoin(title: chat.text("title"), approval: group.flag("join_by_request"),
                                        method: "joinChat", arguments: ["chat_id": id], chatID: id)
                            return
                        }
                    }
                    openLinkedChat(id)
                default:
                    openOtherLink(url)
                }
            } catch {
                if url.scheme?.lowercased() == "tg" { service.errorMessage = error.localizedDescription }
                else if error.localizedDescription == "Link is external" { openOtherLink(url) }
                else { service.errorMessage = error.localizedDescription }
            }
        }
    }

    private func isCurrentMember(of chatID: Int64) async throws -> Bool {
        let me = try await service.query("getMe", [:])
        let sender: JSONObject = ["@type": "messageSenderUser", "user_id": me.number("id")]
        let member = try await service.query("getChatMember", ["chat_id": chatID, "member_id": sender])
        let status = member.object("status")
        switch status.text("@type") {
        case "chatMemberStatusAdministrator", "chatMemberStatusMember": return true
        case "chatMemberStatusCreator", "chatMemberStatusRestricted": return status.flag("is_member")
        default: return false
        }
    }

    private func openOtherLink(_ url: URL) {
        if url.scheme?.lowercased() == "tg" {
            service.errorMessage = "Accessi Gram 尚未支援這種 Telegram 連結。"
        } else { UIApplication.shared.open(url) }
    }

    private func confirmJoin(title: String, approval: Bool, method: String,
                             arguments: JSONObject, chatID: Int64) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: approval ? "申請加入" : "加入", style: .default) { _ in
            Task {
                do {
                    let result = try await self.service.query(method, arguments)
                    self.openLinkedChat(method == "joinChat" ? chatID : result.number("id"))
                } catch {
                    self.service.errorMessage = error.localizedDescription == "INVITE_REQUEST_SENT"
                        ? "已送出加入申請，等待管理員核准。" : error.localizedDescription
                }
            }
        })
        var presenter = navigationController?.visibleViewController
        while let next = presenter?.presentedViewController { presenter = next }
        presenter?.present(alert, animated: true)
    }

    private func openLinkedChat(_ id: Int64) {
        guard let nav = navigationController else { return }
        let open = { nav.pushViewController(UIHostingController(rootView: ChatScreen(chatID: id)), animated: true) }
        if nav.presentedViewController != nil { nav.dismiss(animated: true, completion: open) }
        else { open() }
    }

    private func configureToolbar() {
        title = service.archived ? "封存的對話" : "聊天"
        let archive = UIBarButtonItem(title: service.archived ? "返回聊天" : "封存",
                                      style: .plain, target: self, action: #selector(toggleArchive))
        archive.accessibilityLabel = service.archived ? "返回聊天列表" : "查看封存聊天"
        navigationItem.leftBarButtonItem = archive

        let newChat = UIBarButtonItem(title: "新增聊天", style: .plain,
                                      target: self, action: #selector(openNewChat))
        newChat.accessibilityLabel = "新增聊天"
        let settings = UIBarButtonItem(title: "設定", style: .plain,
                                       target: self, action: #selector(openSettings))
        settings.accessibilityLabel = "設定"
        navigationItem.rightBarButtonItems = [settings, newChat]
    }

    @objc private func toggleArchive() {
        service.toggleArchive()
    }

    @objc private func openNewChat() {
        navigationController?.pushViewController(AccessibleNewChatController(service: service), animated: true)
    }

    @objc private func openSettings() {
        navigationController?.pushViewController(AccessibleSettingsController(service: service), animated: true)
    }

    @objc private func refreshChats() {
        service.loadChats()
    }

    func updateSearchResults(for searchController: UISearchController) {
        searchQuery = searchController.searchBar.text ?? ""
        service.search(searchQuery)
        refreshRows()
    }

    private func refreshRows() {
        var list = service.chats
        if !searchQuery.isEmpty {
            list = list.filter { $0.title.localizedCaseInsensitiveContains(searchQuery) }
            for result in service.searchResults
            where !list.contains(where: { $0.id == result.id }) {
                list.append(result)
            }
        }
        visibleChats = list
        byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })

        var snapshot = NSDiffableDataSourceSnapshot<Int, Int64>()
        snapshot.appendSections([0])
        snapshot.appendItems(list.map(\.id))
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            self?.refreshVisibleCells()
        }
        updateStatus()
    }

    private func refreshVisibleCells() {
        for path in table.indexPathsForVisibleRows ?? [] {
            guard let id = dataSource.itemIdentifier(for: path),
                  let chat = byID[id],
                  let cell = table.cellForRow(at: path) as? AccessibleChatCell else { continue }
            cell.display(chat, service: service) { [weak self] in
                self?.presentRemoval(for: id)
            }
        }
    }

    private func updateStatus() {
        refresh.endRefreshing()
        statusLabel.text = service.chatSyncStatus
        statusLabel.accessibilityLabel = service.chatSyncStatus
        table.backgroundView = visibleChats.isEmpty ? statusLabel : nil
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        let chat = UIHostingController(rootView: ChatScreen(chatID: id))
        chat.title = byID[id]?.title ?? "對話"
        navigationController?.pushViewController(chat, animated: true)
    }

    /// Show the same destructive options through swipe gestures and the
    /// VoiceOver "動作" rotor. Only offer remote deletion if TDLib permits it.
    private func presentRemoval(for chatID: Int64) {
        guard let chat = byID[chatID] else { return }
        let title = chat.removalTitle + "：「" + chat.title + "」"
        if chat.isGroupOrChannel {
            let alert = UIAlertController(
                title: title,
                message: chat.isChannel
                    ? "確認離開此頻道？離開後會從聊天列表移除。"
                    : "確認退出此群組？退出後會從聊天列表移除。",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: chat.removalTitle, style: .destructive) { [weak self] _ in
                self?.service.leaveConversation(chatID: chatID)
            })
            present(alert, animated: true)
            return
        }
        if !chat.canDeleteOnlyForSelf && !chat.canDeleteForAllUsers {
            let notice = UIAlertController(title: "無法刪除對話",
                                           message: "Telegram 目前未允許刪除此對話紀錄。",
                                           preferredStyle: .alert)
            notice.addAction(UIAlertAction(title: "確定", style: .default))
            present(notice, animated: true)
            return
        }
        let alert = UIAlertController(
            title: title,
            message: "選擇刪除範圍。此操作無法復原。",
            preferredStyle: .actionSheet
        )
        if chat.canDeleteOnlyForSelf {
            alert.addAction(UIAlertAction(title: "僅為我刪除", style: .destructive) { [weak self] _ in
                self?.service.deleteChat(chatID: chatID, forEveryone: false)
            })
        }
        if chat.canDeleteForAllUsers {
            alert.addAction(UIAlertAction(title: "為雙方刪除", style: .destructive) { [weak self] _ in
                self?.service.deleteChat(chatID: chatID, forEveryone: true)
            })
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = table
            popover.sourceRect = table.bounds
        }
        present(alert, animated: true)
    }

    func tableView(_ tableView: UITableView,
                   trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let chatID = dataSource.itemIdentifier(for: indexPath),
              let chat = byID[chatID] else { return nil }
        let action = UIContextualAction(style: .destructive, title: chat.removalTitle) { [weak self] _, _, done in
            done(false)
            self?.presentRemoval(for: chatID)
        }
        let configuration = UISwipeActionsConfiguration(actions: [action])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt path: IndexPath) {
        if searchQuery.isEmpty && path.row >= max(0, visibleChats.count - 12) {
            service.loadMoreChats()
        }
    }
}

final class AccessibleSettingCell: UITableViewCell {
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .subtitle, reuseIdentifier: reuseIdentifier)
        textLabel?.font = .preferredFont(forTextStyle: .body)
        textLabel?.adjustsFontForContentSizeCategory = true
        detailTextLabel?.font = .preferredFont(forTextStyle: .footnote)
        detailTextLabel?.adjustsFontForContentSizeCategory = true
        detailTextLabel?.numberOfLines = 0
        isAccessibilityElement = true
        accessibilityLanguage = "zh-TW"
    }
    required init?(coder: NSCoder) { fatalError("Use init(style:reuseIdentifier:)") }

    func display(title: String, detail: String, button: Bool = false) {
        textLabel?.text = title
        detailTextLabel?.text = detail
        accessibilityLabel = detail.isEmpty ? title : "\(title)，\(detail)"
        accessibilityTraits = button ? [.button] : [.staticText]
        accessoryType = button ? .disclosureIndicator : .none
    }
}

@MainActor
final class AccessibleSettingsController: UITableViewController {
    private let service: TelegramService
    private var subscriptions = Set<AnyCancellable>()
    private var lockScreenTestStatus = "點兩下排程，鎖屏後檢查系統通知與聲音"

    init(service: TelegramService) {
        self.service = service
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("Use init(service:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "設定"
        tableView.register(AccessibleSettingCell.self, forCellReuseIdentifier: "setting")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 74
        tableView.accessibilityLanguage = "zh-TW"

        // Update visible status in place rather than reloading a whole section
        // and displacing a VoiceOver cursor in the middle of the page.
        service.$chatSyncStatus.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let path = IndexPath(row: 0, section: 2)
                if let cell = self.tableView.cellForRow(at: path) as? AccessibleSettingCell {
                    cell.display(title: "重新同步對話",
                                 detail: self.service.chatSyncStatus, button: true)
                }
            }
            .store(in: &subscriptions)
        service.$pushDiagnostics.receive(on: DispatchQueue.main)
            .sink { [weak self] diagnostics in
                let path = IndexPath(row: 0, section: 0)
                if let cell = self?.tableView.cellForRow(at: path) as? AccessibleSettingCell {
                    self?.displayNotificationSetting(cell, diagnostics: diagnostics)
                }
            }
            .store(in: &subscriptions)
    }

    private func displayNotificationSetting(_ cell: AccessibleSettingCell, diagnostics: PushNotificationDiagnostics) {
        cell.display(title: "iOS 系統通知", detail: diagnostics.spoken + "。點兩下檢查推播或調整通知權限", button: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 4 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 3 : 1
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        ["通知與震動", "說明與協助", "聊天資料", "帳號"][section]
    }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "setting", for: path) as! AccessibleSettingCell
        switch path.section {
        case 0:
            if path.row == 0 {
                displayNotificationSetting(cell, diagnostics: service.pushDiagnostics)
            } else if path.row == 2 {
                cell.display(title: "本機鎖屏通知測試", detail: lockScreenTestStatus, button: true)
            } else {
                cell.display(title: "App 開啟時新訊息震動",
                             detail: service.foregroundVibrationEnabled ? "已開啟，點兩下關閉" : "已關閉，點兩下開啟",
                             button: true)
            }
        case 1:
            cell.display(title: "使用指南", detail: "閱讀旁白翻頁、訊息操作、語音和翻譯說明",
                         button: true)
        case 2:
            cell.display(title: "重新同步對話", detail: service.chatSyncStatus, button: true)
        default:
            cell.display(title: "登出 Telegram", detail: "須再次確認才會登出", button: true)
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        switch path.section {
        case 0:
            if path.row == 0 {
                SystemNotificationManager.refreshAuthorizationStatus(interactive: true)
                return
            }
            if path.row == 2 {
                Task { [weak self] in
                    let result = await SystemNotificationManager.scheduleLockScreenTest()
                    guard let self else { return }
                    self.lockScreenTestStatus = result
                    if let cell = self.tableView.cellForRow(at: path) as? AccessibleSettingCell {
                        cell.display(title: "本機鎖屏通知測試", detail: result, button: true)
                    }
                    UIAccessibility.post(notification: .announcement, argument: result)
                }
                return
            }
            service.toggleForegroundVibration()
            if let cell = tableView.cellForRow(at: path) as? AccessibleSettingCell {
                cell.display(title: "App 開啟時新訊息震動",
                             detail: service.foregroundVibrationEnabled ? "已開啟，點兩下關閉" : "已關閉，點兩下開啟",
                             button: true)
            }
            UIAccessibility.post(notification: .announcement,
                argument: service.foregroundVibrationEnabled ? "新訊息震動已開啟" : "新訊息震動已關閉")
        case 1:
            navigationController?.pushViewController(AccessibleHelpController(style: .insetGrouped), animated: true)
        case 2:
            service.loadChats()
            UIAccessibility.post(notification: .announcement,
                                 argument: "已要求重新同步 Telegram 對話")
        default:
            let alert = UIAlertController(title: "確認登出",
                                          message: "登出此裝置上的 Telegram 帳號？",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "登出", style: .destructive) { [weak self] _ in
                self?.service.logOut()
            })
            present(alert, animated: true)
        }
    }
}

@MainActor
final class AccessibleNewChatController: UITableViewController, UISearchResultsUpdating {
    private let service: TelegramService
    private let usernameInput = UITextField()
    private let search = UISearchController(searchResultsController: nil)
    private var allContacts: [TelegramContact] = []
    private var searchQuery = ""
    private var subscriptions = Set<AnyCancellable>()

    init(service: TelegramService) {
        self.service = service
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("Use init(service:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "新增聊天"
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        usernameInput.placeholder = "輸入 @username"
        usernameInput.autocapitalizationType = .none
        usernameInput.autocorrectionType = .no
        usernameInput.accessibilityLabel = "Telegram 使用者名稱"
        usernameInput.accessibilityLanguage = "zh-TW"
        usernameInput.translatesAutoresizingMaskIntoConstraints = false
        search.searchResultsUpdater = self
        search.searchBar.placeholder = "搜尋聯絡人"
        search.obscuresBackgroundDuringPresentation = false
        navigationItem.searchController = search
        definesPresentationContext = true
        service.$contacts.receive(on: DispatchQueue.main)
            .sink { [weak self] contacts in
                self?.allContacts = contacts
                self?.tableView.reloadData()
            }.store(in: &subscriptions)
        service.loadContacts()
    }

    private var contacts: [TelegramContact] {
        if searchQuery.isEmpty { return allContacts }
        return allContacts.filter { $0.name.localizedCaseInsensitiveContains(searchQuery) }
    }

    func updateSearchResults(for searchController: UISearchController) {
        searchQuery = searchController.searchBar.text ?? ""
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 2 : contacts.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "依使用者名稱搜尋" : "聯絡人"
    }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        if path.section == 0 && path.row == 0 {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.contentView.addSubview(usernameInput)
            NSLayoutConstraint.activate([
                usernameInput.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 12),
                usernameInput.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -12),
                usernameInput.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16),
                usernameInput.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16)
            ])
            cell.isAccessibilityElement = false
            return cell
        }
        let cell = AccessibleSettingCell(style: .subtitle, reuseIdentifier: nil)
        if path.section == 0 {
            cell.display(title: "尋找使用者或頻道", detail: "以 username 查詢並開啟聊天", button: true)
        } else {
            cell.display(title: contacts[path.row].name, detail: "點兩下開始聊天", button: true)
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        if path.section == 0 && path.row == 1 {
            service.findUsername(usernameInput.text ?? "") { [weak self] chatID in
                if let chatID { self?.open(chatID) }
            }
        } else if path.section == 1 {
            let userID = contacts[path.row].id
            service.createPrivateChat(userID: userID) { [weak self] chatID in
                if let chatID { self?.open(chatID) }
            }
        }
    }

    private func open(_ chatID: Int64) {
        navigationController?.pushViewController(UIHostingController(rootView: ChatScreen(chatID: chatID)), animated: true)
    }
}
