import SwiftUI
import UIKit

/// Single, shared timeline for personal chats, channels and groups.
struct AccessibleMessageTimeline: UIViewRepresentable {
    @ObservedObject var thread: MessageThread
    let service: TelegramService
    let onMenu: (TelegramMessage) -> Void
    let onReply: (TelegramMessage) -> Void
    let onMedia: (TelegramMessage) -> Void
    let onBotMenu: (TelegramMessage) -> Void
    let onOpenLink: (TelegramMessageLink) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(thread: thread, service: service, onMenu: onMenu,
                    onReply: onReply, onMedia: onMedia, onBotMenu: onBotMenu,
                    onOpenLink: onOpenLink)
    }

    func makeUIView(context: Context) -> PagingTableView {
        let table = PagingTableView(frame: .zero, style: .plain)
        table.backgroundColor = UIColor.systemBackground
        table.showsVerticalScrollIndicator = false
        table.showsHorizontalScrollIndicator = false
        table.separatorStyle = .none
        table.observeReadingMode()
        table.estimatedRowHeight = 72
        table.rowHeight = UITableView.automaticDimension
        table.register(MessageRow.self, forCellReuseIdentifier: "Message")
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.olderAction = { [weak coordinator = context.coordinator] in
            coordinator?.loadOlder()
        }
        table.keyboardDismissMode = .interactive
        return table
    }

    func updateUIView(_ table: PagingTableView, context: Context) {
        context.coordinator.onMenu = onMenu
        context.coordinator.onReply = onReply
        context.coordinator.onMedia = onMedia
        context.coordinator.onBotMenu = onBotMenu
        context.coordinator.onOpenLink = onOpenLink
        context.coordinator.apply(thread.messages, to: table)
    }

    @MainActor
    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        let thread: MessageThread
        let service: TelegramService
        var rendered: [TelegramMessage] = []
        var initialScrollDone = false
        private var revision = 0

        // Reuse measured estimates when swiping back across a tall row.
        // Auto Layout still owns the actual height.
        private struct Estimate {
            let width: CGFloat
            let category: UIContentSizeCategory
            let height: CGFloat
            let limit: CGFloat
        }
        private var estimates: [Int64: Estimate] = [:]

        func tableView(_ tableView: UITableView, estimatedHeightForRowAt path: IndexPath) -> CGFloat {
            guard rendered.indices.contains(path.row),
                  let estimate = estimates[rendered[path.row].id],
                  estimate.width == tableView.bounds.width,
                  estimate.limit == (tableView as? PagingTableView)?.readingLimit,
                  estimate.category == tableView.traitCollection.preferredContentSizeCategory
            else { return tableView.estimatedRowHeight }
            return estimate.height
        }

        func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell,
                       forRowAt indexPath: IndexPath) {
            // An insertion can change index paths before this callback arrives.
            guard let row = cell as? MessageRow, let message = row.displayed,
                  row.bounds.height > 0, row.bounds.width == tableView.bounds.width else { return }
            if estimates.count >= 512 { estimates.removeAll(keepingCapacity: true) }
            estimates[message.id] = Estimate(width: row.bounds.width,
                category: row.traitCollection.preferredContentSizeCategory, height: row.bounds.height,
                limit: row.readingLimit)
        }
        var onMenu: (TelegramMessage) -> Void
        var onReply: (TelegramMessage) -> Void
        var onMedia: (TelegramMessage) -> Void
        var onBotMenu: (TelegramMessage) -> Void
        var onOpenLink: (TelegramMessageLink) -> Void

        init(thread: MessageThread, service: TelegramService,
             onMenu: @escaping (TelegramMessage) -> Void,
             onReply: @escaping (TelegramMessage) -> Void,
             onMedia: @escaping (TelegramMessage) -> Void,
             onBotMenu: @escaping (TelegramMessage) -> Void,
             onOpenLink: @escaping (TelegramMessageLink) -> Void) {
            self.thread = thread
            self.service = service
            self.onMenu = onMenu
            self.onReply = onReply
            self.onMedia = onMedia
            self.onBotMenu = onBotMenu
            self.onOpenLink = onOpenLink
        }

        private func focusSearchResult(in table: UITableView) {
            guard let id = thread.focusMessageID,
                  let index = rendered.firstIndex(where: { $0.id == id }) else { return }
            thread.focusMessageID = nil
            let path = IndexPath(row: index, section: 0)
            table.layoutIfNeeded()
            table.scrollToRow(at: path, at: .middle, animated: false)
            table.layoutIfNeeded()
            DispatchQueue.main.async {
                if let cell = table.cellForRow(at: path) {
                    UIAccessibility.post(notification: .layoutChanged, argument: cell)
                }
            }
        }

        func loadOlder() { service.older(thread.chatID) }
        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            rendered.count
        }

        func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "Message", for: path) as! MessageRow
            cell.readingLimit = (tableView as? PagingTableView)?.readingLimit ?? 0
            configure(cell, message: rendered[path.row], index: path.row)
            return cell
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt path: IndexPath) {
            // Load well before VoiceOver reaches the beginning; no focus notification here.
            if path.row < 30 && thread.hasMore && !thread.loading { loadOlder() }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if scrollView.contentOffset.y < 750 && thread.hasMore && !thread.loading && !rendered.isEmpty {
                loadOlder()
            }
        }

        func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
            onMenu(rendered[path.row])
            tableView.deselectRow(at: path, animated: false)
        }

        private func configure(_ cell: MessageRow, message: TelegramMessage, index: Int) {
            let copy = message
            cell.configure(copy) { [weak self] in
                self?.onMenu(copy)
            } onMedia: { [weak self] in
                self?.onMedia(copy)
            } onTranslate: { [weak self] in
                self?.service.translate(copy)
            } onReply: { [weak self] in
                self?.onReply(copy)
            } onBot: { [weak self] in
                self?.onBotMenu(copy)
            } onDelete: { [weak self] in
                self?.service.delete(copy)
            } onOpenLink: { [weak self] link in
                self?.onOpenLink(link)
            }
        }

        func apply(_ messages: [TelegramMessage], to table: UITableView) {
            if rendered == messages {
                focusSearchResult(in: table)
                return
            }
            revision &+= 1
            let update = revision
            let old = rendered
            let oldIDs = old.map(\.id)
            let newIDs = messages.map(\.id)

            if oldIDs == newIDs {
                rendered = messages
                for path in table.indexPathsForVisibleRows ?? [] {
                    if let cell = table.cellForRow(at: path) as? MessageRow, path.row < messages.count,
                       cell.displayed != messages[path.row] {
                        configure(cell, message: messages[path.row], index: path.row)
                    }
                }
                focusSearchResult(in: table)
                return
            }

            let visible = table.indexPathsForVisibleRows ?? []
            let focused = visible.first { table.cellForRow(at: $0)?.accessibilityElementIsFocused() == true }
            let firstVisible = focused ?? visible.first
            let anchorID = firstVisible.flatMap { $0.row < old.count ? old[$0.row].id : nil }
            let anchorOffset = firstVisible.map { table.rectForRow(at: $0).minY - table.contentOffset.y } ?? 0
            let atBottom = table.contentSize.height - table.contentOffset.y - table.bounds.height < 100
            let firstLoad = old.isEmpty

            let difference = newIDs.difference(from: oldIDs)
            let removed = difference.compactMap { change -> IndexPath? in
                if case .remove(let offset, _, _) = change { return IndexPath(row: offset, section: 0) }
                return nil
            }
            let added = difference.compactMap { change -> IndexPath? in
                if case .insert(let offset, _, _) = change { return IndexPath(row: offset, section: 0) }
                return nil
            }
            // Only compensate for structural changes above the reading position.
            // In particular, a new message at the end must never undo a swipe.
            let appendedOnly = removed.isEmpty && added.allSatisfy { $0.row >= old.count }
            let anchorIndex = appendedOnly ? nil : anchorID.flatMap { newIDs.firstIndex(of: $0) }
            let shifted = !appendedOnly && anchorIndex != firstVisible?.row
            rendered = messages

            if firstLoad {
                table.reloadData()
                table.layoutIfNeeded()
                if !initialScrollDone, !messages.isEmpty {
                    initialScrollDone = true
                    let end = IndexPath(row: messages.count - 1, section: 0)
                    table.scrollToRow(at: end, at: .bottom, animated: false)
                    // Routine first loads do not steal focus; explicit search jumps do.
                }
                focusSearchResult(in: table)
                return
            }

            UIView.performWithoutAnimation {
                table.performBatchUpdates {
                    if !removed.isEmpty { table.deleteRows(at: removed, with: .none) }
                    if !added.isEmpty { table.insertRows(at: added, with: .none) }
                } completion: { [weak self] _ in
                    guard let self, self.revision == update else { return }
                    if atBottom && !UIAccessibility.isVoiceOverRunning,
                       newIDs.last != oldIDs.last, let last = newIDs.indices.last {
                        table.scrollToRow(at: IndexPath(row: last, section: 0), at: .bottom, animated: false)
                    } else if shifted, let index = anchorIndex,
                              !table.isTracking, !table.isDecelerating,
                              !table.visibleCells.contains(where: {
                                  $0.accessibilityElementIsFocused() && ($0 as? MessageRow)?.displayed?.id != anchorID
                              }) {
                        // Keep the identical message in precisely the same visual position
                        // after older history rows are inserted above it.
                        let y = table.rectForRow(at: IndexPath(row: index, section: 0)).minY - anchorOffset
                        let top = -table.adjustedContentInset.top
                        let bottom = table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom
                        let target = max(top, min(y, bottom))
                        if abs(table.contentOffset.y - target) > 0.5 {
                            table.setContentOffset(CGPoint(x: table.contentOffset.x, y: target), animated: false)
                        }
                    }
                    // Reconfigure changed visible rows without table reload or VoiceOver notifications.
                    for path in table.indexPathsForVisibleRows ?? [] {
                        if path.row < messages.count, let cell = table.cellForRow(at: path) as? MessageRow,
                           cell.displayed != messages[path.row] {
                            self.configure(cell, message: messages[path.row], index: path.row)
                        }
                    }
                    self.focusSearchResult(in: table)
                }
            }
        }
    }
}

final class PagingTableView: UITableView {
    var olderAction: (() -> Void)?

    // A page must contain more than one accessibility element, even when
    // the body is thousands of lines of code. Zero restores full visual text.
    var readingLimit: CGFloat {
        guard UIAccessibility.isVoiceOverRunning else { return 0 }
        let height = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
        guard height > 0 else { return 160 }
        return max(1, min(240, floor(height * 0.42) - 20))
    }

    func observeReadingMode() {
        NotificationCenter.default.addObserver(self, selector: #selector(refreshReadingMode),
            name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
    }

    @objc private func refreshReadingMode() {
        setNeedsLayout()
    }

    private var lastLimit: CGFloat = -1
    override func layoutSubviews() {
        super.layoutSubviews()
        let limit = readingLimit
        guard limit != lastLimit else { return }
        lastLimit = limit
        // Wait until keyboard/rotation changes settle before resizing visible rows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.readingLimit == limit else { return }
            let rows = self.visibleCells.compactMap { $0 as? MessageRow }
            guard rows.contains(where: { $0.readingLimit != limit }) else { return }
            UIView.performWithoutAnimation {
                for row in rows { row.readingLimit = limit }
                self.performBatchUpdates(nil)
            }
        }
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if direction == .down && contentOffset.y < 750 { olderAction?() }
        return super.accessibilityScroll(direction)
    }
}

final class MessageRow: UITableViewCell {
    private var onActivate: (() -> Void)?
    private let content = UILabel()
    private(set) var displayed: TelegramMessage?
    private lazy var heightLimit = content.heightAnchor.constraint(lessThanOrEqualToConstant: 1)
    var readingLimit: CGFloat = 0 {
        didSet {
            guard readingLimit != oldValue else { return }
            heightLimit.constant = max(content.font.lineHeight.rounded(.up), readingLimit)
            heightLimit.isActive = readingLimit > 0
        }
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .default, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        isAccessibilityElement = true
        accessibilityLanguage = "zh-TW"
        accessibilityTraits = [.staticText]
        content.isAccessibilityElement = false
        content.translatesAutoresizingMaskIntoConstraints = false
        content.numberOfLines = 0
        heightLimit.priority = UILayoutPriority(999)
        content.lineBreakMode = .byTruncatingTail
        content.font = UIFont.preferredFont(forTextStyle: .body)
        content.adjustsFontForContentSizeCategory = true
        contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(
        _ message: TelegramMessage,
        onActivate: @escaping () -> Void,
        onMedia: @escaping () -> Void,
        onTranslate: @escaping () -> Void,
        onReply: @escaping () -> Void,
        onBot: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onOpenLink: @escaping (TelegramMessageLink) -> Void
    ) {
        displayed = message
        content.text = "\(message.sender)\n\(message.body)\n\(TelegramMessage.timestamp.string(from: message.date))"
        accessibilityAttributedLabel = VoiceOverLanguageLabel.attributed(message.spoken)
        accessibilityLanguage = "zh-TW"
        accessibilityHint = (message.fileKind == "voice")
            ? "點兩下播放語音訊息；上下滑動可選擇其他操作"
            : message.fileKind == "audio"
                ? "點兩下播放音訊；上下滑動可選擇其他操作"
                : "上下滑動選擇翻譯、回覆或其他操作，點兩下開啟訊息選單"
        self.onActivate = (message.fileKind == "voice" || message.fileKind == "audio")
            ? onMedia : onActivate
        var actions = [
            UIAccessibilityCustomAction(name: "翻譯成繁體中文") { _ in onTranslate(); return true },
            UIAccessibilityCustomAction(name: "回覆") { _ in onReply(); return true },
            UIAccessibilityCustomAction(name: "複製訊息") { _ in
                UIPasteboard.general.string = message.body
                UIAccessibility.post(notification: .announcement, argument: "已複製訊息")
                return true
            },
            UIAccessibilityCustomAction(name: "更多操作") { _ in onActivate(); return true }
        ]
        for link in message.links {
            actions.append(UIAccessibilityCustomAction(name: "開啟連結，\(link.title)") { _ in
                onOpenLink(link)
                return true
            })
        }
        if message.fileID > 0 {
            let name = message.fileKind == "voice" || message.fileKind == "audio"
                ? "播放語音訊息" : "開啟附件"
            actions.append(UIAccessibilityCustomAction(name: name) { _ in onMedia(); return true })
        }
        if !message.buttons.isEmpty || !message.keyboardButtons.isEmpty {
            actions.append(UIAccessibilityCustomAction(name: "展開機器人選單") { _ in onBot(); return true })
        }
        if message.outgoing {
            actions.append(UIAccessibilityCustomAction(name: "刪除訊息") { _ in onDelete(); return true })
        }
        accessibilityCustomActions = actions
    }

    override func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        // VoiceOver swipes from the composer into a message: dismiss
        // the keyboard without moving the current VoiceOver message focus.
        if UIAccessibility.isVoiceOverRunning {
            ComposerBarView.active?.dismissKeyboardForReading()
        }
    }

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        displayed = nil
        onActivate = nil
        accessibilityCustomActions = nil
    }
}
