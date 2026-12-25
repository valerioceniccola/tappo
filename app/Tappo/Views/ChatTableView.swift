import AppKit
import SwiftUI

/// The chat list as a plain NSTableView: selecting a chat costs no SwiftUI
/// diff of hundreds of rows, and a changed chat redraws only its own row.
struct ChatTableView: NSViewRepresentable {
    let chats: [ChatSummary]
    /// Messages found by the search: a "Messaggi" heading, then one row each.
    let hits: [MessageHit]
    let selectedId: String?
    /// "sta scrivendo…" and the like, by chat.
    let activities: [String: String]
    let connected: Bool
    /// Filter and search: when they change, the list starts from the top.
    let listKey: String
    let model: AppModel
    let onConfirm: (PendingChatAction) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = ChatTable()
        // Typing a letter in the list once jumped to a chat starting with it.
        table.allowsTypeSelect = false
        table.onPick = { [weak coordinator = context.coordinator] row in coordinator?.pick(row) }
        table.headerView = nil
        table.style = .sourceList
        // The row draws its own selection (ChatRowView): the source list's
        // material otherwise turns it gray whenever the window is not key.
        table.selectionHighlightStyle = .none
        table.rowHeight = 70
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = .clear
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        let column = NSTableColumn(identifier: .init("chat"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        table.setAccessibilityLabel("Chat")

        let scroll = OverlayScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        weak var table: NSTableView?
        private var parent: ChatTableView?
        private var chats: [ChatSummary] = []
        private var hits: [MessageHit] = []
        /// The "Messaggi" heading's row, when there are hits.
        private var headerRow: Int { hits.isEmpty ? -1 : chats.count }
        private func hit(at row: Int) -> MessageHit? {
            let i = row - chats.count - 1
            return hits.indices.contains(i) ? hits[i] : nil
        }
        /// The chat a row opens: its own, or the one a found message is in.
        private func chatId(at row: Int) -> String? {
            if row >= 0 && row < chats.count { return chats[row].id }
            return hit(at: row)?.chat.id
        }
        private var activities: [String: String] = [:]
        private var connected = false
        private var listKey: String?
        /// Selection set from the model, not by the user: not sent back.
        private var settingSelection = false

        func update(_ view: ChatTableView) {
            parent = view
            guard let table else { return }
            let old = chats, oldActivities = activities, oldHits = hits
            chats = view.chats
            hits = view.hits
            activities = view.activities
            if hits != oldHits {
                table.reloadData()
            } else if view.connected != connected {
                connected = view.connected
                // Photos missing so far can be fetched now.
                table.reloadData()
            } else if old.map(\.id) == chats.map(\.id) {
                let changed = IndexSet(chats.indices.filter {
                    chats[$0] != old[$0] || activities[chats[$0].id] != oldActivities[chats[$0].id]
                })
                if !changed.isEmpty {
                    table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
                }
            } else {
                table.reloadData()
            }
            select(view.selectedId)
            if listKey != view.listKey {
                let first = listKey == nil
                listKey = view.listKey
                if !first { table.scroll(.zero) }
            }
        }

        private func select(_ id: String?) {
            guard let table else { return }
            let row = id.flatMap { id in chats.firstIndex { $0.id == id } } ?? -1
            guard table.selectedRow != row else { return }
            settingSelection = true
            if row >= 0 {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                // Chats changed from the keyboard elsewhere stay in view.
                table.scrollRowToVisible(row)
            } else {
                table.deselectAll(nil)
            }
            settingSelection = false
        }

        // MARK: Table

        func numberOfRows(in tableView: NSTableView) -> Int { chats.count + (hits.isEmpty ? 0 : hits.count + 1) }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { row == headerRow ? 34 : 70 }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { row != headerRow }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let parent else { return nil }
            if row == headerRow {
                let id = NSUserInterfaceItemIdentifier("hitsHeader")
                let label = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField) ?? {
                    let label = NSTextField(labelWithString: "Messaggi")
                    label.identifier = id
                    label.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold)
                    label.textColor = .controlAccentColor
                    return label
                }()
                return HitsHeader(label)
            }
            let id = NSUserInterfaceItemIdentifier("chat")
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? ChatCell) ?? {
                let cell = ChatCell()
                cell.identifier = id
                return cell
            }()
            if let hit = hit(at: row) {
                cell.configure(hit.chat, activity: nil, model: parent.model, online: connected)
                return cell
            }
            guard row < chats.count else { return nil }
            let chat = chats[row]
            cell.configure(chat, activity: activities[chat.id], model: parent.model, online: connected)
            return cell
        }

        /// A click or an arrow key: the model changes first, and the row is
        /// highlighted in the same update that shows the chat.
        func pick(_ row: Int) {
            guard let parent else { return }
            if let hit = hit(at: row) {
                // A found message: its chat, scrolled to it and highlighted.
                parent.model.open(hit.chat.id, at: hit.messageId)
                return
            }
            guard row >= 0, row < chats.count else { return }
            let id = chats[row].id
            if parent.model.selectedChatId != id {
                parent.model.selectedChatId = id
            } else {
                // The open chat clicked again: from its details, back to it.
                NotificationCenter.default.post(name: .chatReselected, object: id)
            }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("chatRow")
            return (tableView.makeView(withIdentifier: id, owner: nil) as? ChatRowView) ?? {
                let view = ChatRowView()
                view.identifier = id
                return view
            }()
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !settingSelection, let table, let parent else { return }
            let row = table.selectedRow
            if let hit = hit(at: row) {
                if parent.model.selectedChatId != hit.chat.id || parent.model.pendingJump == nil {
                    parent.model.open(hit.chat.id, at: hit.messageId)
                }
                return
            }
            let id = chatId(at: row)
            if parent.model.selectedChatId != id {
                parent.model.selectedChatId = id
            } else {
                // The open chat clicked again: from its details, back to it.
                NotificationCenter.default.post(name: .chatReselected, object: id)
            }
        }

        // MARK: Right-click menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let parent, table.clickedRow >= 0, table.clickedRow < chats.count else { return }
            for item in ChatMenuItems.items(for: chats[table.clickedRow], model: parent.model, confirm: parent.onConfirm) {
                menu.addItem(item)
            }
        }
    }
}

/// Opens a chat on mouse down, not on mouse up as NSTableView selects, and
/// leaves the highlight to the model: the row turns blue together with the
/// chat appearing, not a click earlier.
final class ChatTable: NSTableView {
    var onPick: (Int) -> Void = { _ in }
    /// Set while moving through chats with the arrows: the conversation then
    /// leaves the keyboard to the list instead of focusing its composer.
    static var browsingByKeys = false

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return super.mouseDown(with: event) }
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return super.mouseDown(with: event) }
        ChatTable.browsingByKeys = false
        window?.makeFirstResponder(self)
        onPick(row)
        // A click opens the chat ready to write: the composer takes the
        // keyboard back from the list (also for the chat already open).
        DispatchQueue.main.async { NotificationCenter.default.post(name: .typeIntoComposer, object: nil) }
    }

    override func keyDown(with event: NSEvent) {
        // Text typed while the list has the keyboard goes to the composer.
        if event.modifierFlags.intersection([.command, .control]).isEmpty,
           let chars = event.characters, let scalar = chars.unicodeScalars.first,
           !CharacterSet.controlCharacters.contains(scalar),
           !(0xF700...0xF8FF).contains(scalar.value) {
            NotificationCenter.default.post(name: .typeIntoComposer, object: event)
            return
        }
        let down = event.keyCode == 125, up = event.keyCode == 126
        guard (down || up), event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
            return super.keyDown(with: event)
        }
        let current = selectedRow
        let next = current < 0 ? 0 : current + (down ? 1 : -1)
        guard next >= 0, next < numberOfRows else { return }
        scrollRowToVisible(next)
        ChatTable.browsingByKeys = true
        onPick(next)
    }
}

/// The open chat as in Messages: a rounded capsule in the system accent
/// color, white texts. Drawn only from the selection the model sets, so it
/// comes with the chat, never before it; thin separators after the avatar.
final class ChatRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { isSelected ? .emphasized : .normal }

    /// The source-list style insets the cell ~10 pt more on each side; the
    /// cell takes the whole row so its own margins are the real ones.
    override func layout() {
        super.layout()
        for case let cell as NSTableCellView in subviews where cell.frame != bounds { cell.frame = bounds }
    }
    /// The system's own focused look stays off: ours is the same whoever
    /// has the keyboard.
    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override var isSelected: Bool {
        didSet {
            guard isSelected != oldValue else { return }
            needsDisplay = true
            // With no system highlight, AppKit does not always pass the
            // style down: do it, so the cell turns its texts white at once.
            for case let cell as NSTableCellView in subviews { cell.backgroundStyle = interiorBackgroundStyle }
        }
    }

    override func drawSeparator(in dirtyRect: NSRect) {}

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if isSelected {
            NSColor.controlAccentColor.setFill()
            // Telegram's: 64 pt tall, 3 pt in from every side, 14 pt corners.
            NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 14, yRadius: 14).fill()
            return
        }
        guard !isNextRowSelected else { return }
        NSColor.separatorColor.setFill()
        // From the text to the list's right edge, as in Telegram.
        NSRect(x: 70, y: bounds.maxY - 0.5, width: bounds.width - 70, height: 0.5).fill()
    }
}

/// The right-click menu of a chat, as AppKit items (same entries as ChatMenu).
@MainActor
enum ChatMenuItems {
    static func items(for chat: ChatSummary, model: AppModel, confirm: @escaping (PendingChatAction) -> Void) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let id = chat.id
        if chat.unreadCount > 0 {
            items.append(BlockMenuItem("Segna come già letto") { model.chatAction(id, .markRead) })
        } else {
            items.append(BlockMenuItem("Segna come da leggere") { model.chatAction(id, .markUnread) })
        }
        items.append(BlockMenuItem(chat.pinned ? "Rimuovi dai fissati" : "Fissa chat") {
            model.chatAction(id, chat.pinned ? .unpin : .pin)
        })
        if chat.muted {
            items.append(BlockMenuItem("Riattiva notifiche") { model.chatAction(id, .unmute) })
        } else {
            let sub = NSMenu()
            func mute(_ hours: Int) {
                model.chatAction(id, .mute(until: Int64(Date().timeIntervalSince1970) + Int64(hours * 3600)))
            }
            sub.addItem(BlockMenuItem("8 ore") { mute(8) })
            sub.addItem(BlockMenuItem("1 settimana") { mute(24 * 7) })
            sub.addItem(BlockMenuItem("Sempre") { model.chatAction(id, .mute(until: -1)) })
            let item = NSMenuItem(title: "Silenzia notifiche", action: nil, keyEquivalent: "")
            item.submenu = sub
            items.append(item)
        }
        items.append(BlockMenuItem(chat.archived ? "Rimuovi dall'archivio" : "Archivia chat") {
            model.chatAction(id, chat.archived ? .unarchive : .archive)
        })
        if id.hasSuffix("@s.whatsapp.net"), let number = id.split(separator: "@").first {
            items.append(BlockMenuItem("Copia numero") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("+" + number, forType: .string)
            })
        }
        items.append(.separator())
        items.append(BlockMenuItem("Svuota chat…") {
            confirm(PendingChatAction(chatId: id, action: .clear, title: "Svuotare \(chat.title)?",
                                      message: "I messaggi verranno eliminati su questo Mac e sul telefono.",
                                      button: "Svuota chat"))
        })
        items.append(BlockMenuItem("Elimina chat…") {
            confirm(PendingChatAction(chatId: id, action: .delete, title: "Eliminare \(chat.title)?",
                                      message: "La chat e i suoi messaggi verranno eliminati su questo Mac e sul telefono.",
                                      button: "Elimina chat"))
        })
        return items
    }
}

/// One row of the chat list: photo, name, time, last message, badges.
final class ChatCell: NSTableCellView {
    private let avatar = AvatarView()
    private let title = ChatCell.label(.systemFont(ofSize: NSFont.systemFontSize))
    // Telegram's sizes (owner's side-by-side screenshot): time ~15% larger
    // than the caption, preview 13 pt on 16 pt lines.
    private let time = ChatCell.label(.monospacedDigitSystemFont(ofSize: 12, weight: .regular))
    private let preview = ChatCell.label(.systemFont(ofSize: 13))
    private let badge = BadgeView()
    private let muted = NSImageView()
    private let pin = NSImageView()
    private var chat: ChatSummary?
    private var activity: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.lineBreakMode = .byTruncatingTail
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        preview.lineBreakMode = .byTruncatingTail
        preview.maximumNumberOfLines = 2
        preview.cell?.wraps = true
        time.alignment = .right
        for (view, name, size) in [(muted, "bell.slash.fill", CGFloat(9)), (pin, "pin.fill", CGFloat(11))] {
            view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
            view.contentTintColor = .tertiaryLabelColor
        }
        for v in [avatar, title, time, preview, badge, muted, pin] as [NSView] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func label(_ font: NSFont) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = font
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        return label
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if let chat { apply(chat) } }
    }

    func configure(_ chat: ChatSummary, activity: String?, model: AppModel, online: Bool) {
        let photoChanged = self.chat?.id != chat.id
        self.chat = chat
        self.activity = activity
        if photoChanged { avatar.configure(title: chat.title, id: chat.photoId, isGroup: chat.isGroup) }
        avatar.load(chat.photoId, core: model.core, online: online)
        apply(chat)
        needsLayout = true
    }

    /// Texts and colors; white on the selected (emphasized) row, as in a sidebar.
    private func apply(_ chat: ChatSummary) {
        // From the row itself: the table also sets the cells' style when
        // the window goes inactive, and the time and preview stayed gray
        // on the blue capsule.
        let selected = (superview as? NSTableRowView)?.isSelected ?? (backgroundStyle == .emphasized)
        let accent = NSColor(Palette.accent)
        let unread = chat.unreadCount > 0
        title.stringValue = chat.title
        // Medium, as in Telegram; unread ones stand out by their badge.
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = selected ? .white : .labelColor
        // The ticks of our last message sit left of the time, as in Telegram.
        let timeColor: NSColor = selected ? .white.withAlphaComponent(0.75) : (unread ? accent : .secondaryLabelColor)
        let timeText = NSMutableAttributedString(attributedString: ticksText(chat, selected: selected, font: time.font ?? .systemFont(ofSize: 12)))
        timeText.append(NSAttributedString(string: Formatters.listTime(chat.lastMessageAt),
                                           attributes: [.font: time.font ?? .systemFont(ofSize: 12), .foregroundColor: timeColor]))
        time.attributedStringValue = timeText
        preview.attributedStringValue = previewText(chat, selected: selected, accent: accent)
        badge.isHidden = !unread
        // "@" in front when one of the unread messages tags us, as in WhatsApp.
        if unread { badge.configure(chat.mentioned ? "@ \(chat.unreadCount)" : "\(chat.unreadCount)", color: selected ? .white.withAlphaComponent(0.3) : chat.muted ? .secondaryLabelColor : accent) }
        muted.isHidden = !chat.muted
        pin.isHidden = !chat.pinned
        let iconColor: NSColor = selected ? .white.withAlphaComponent(0.75) : .tertiaryLabelColor
        muted.contentTintColor = iconColor
        pin.contentTintColor = iconColor
        setAccessibilityLabel([chat.title, unread ? "\(chat.unreadCount) non letti" : nil, activity ?? chat.lastMessagePreview]
            .compactMap { $0 }.joined(separator: ", "))
    }

    /// The state of our last message (clock, ticks, failure), then a space.
    private func ticksText(_ chat: ChatSummary, selected: Bool, font: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if chat.lastMessageFromMe {
            let tick = selected ? NSColor.white.withAlphaComponent(0.75) : .secondaryLabelColor
            func symbol(_ name: String, _ color: NSColor, kern: CGFloat = 0) {
                guard let image = NativeBubble.symbolImage(name, color, size: 9, weight: .semibold) else { return }
                let a = NSTextAttachment()
                a.image = image
                let s = NSMutableAttributedString(attachment: a)
                if kern != 0 { s.addAttribute(.kern, value: kern, range: NSRange(location: 0, length: s.length)) }
                out.append(s)
            }
            switch chat.lastMessageStatus {
            case .pending: symbol("clock", tick)
            case .sent: out.append(Ticks.attachment(1, tick, font: font))
            case .delivered: out.append(Ticks.attachment(2, tick, font: font))
            case .read:
                let blue = selected ? NSColor.white.withAlphaComponent(0.75) : NSColor(Palette.readTicks)
                out.append(Ticks.attachment(2, blue, font: font))
            case .failed: symbol("exclamationmark.circle.fill", .systemRed)
            }
            out.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        return out
    }

    private func previewText(_ chat: ChatSummary, selected: Bool, accent: NSColor) -> NSAttributedString {
        let font = preview.font ?? .preferredFont(forTextStyle: .callout)
        if let activity {
            return NSAttributedString(string: activity, attributes: [.font: font, .foregroundColor: selected ? .white : accent])
        }
        let gray: NSColor = selected ? .white.withAlphaComponent(0.75) : .secondaryLabelColor
        let out = NSMutableAttributedString()
        // Our "Tu:" ticks moved next to the time; a draft or typing shows as before.
        out.append(NSAttributedString(string: chat.lastMessagePreview ?? " ", attributes: [.font: font, .foregroundColor: gray]))
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        // Telegram's 16 pt lines.
        style.minimumLineHeight = 16
        style.maximumLineHeight = 16
        out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        return out
    }

    override func layout() {
        super.layout()
        // Measured from the row, not the cell: with the window active the
        // source-list table insets the cell again (~17 pt a side) after the
        // row has laid it out, and the margins doubled.
        let dx = frame.minX
        let w = (superview?.bounds.width ?? bounds.width) - dx, h = bounds.height
        // Telegram's proportions (owner's screenshots): 70 pt rows, the
        // 50 pt photo 10 pt from the list and 10 from the top, text 10 pt
        // after it, time and badges 10 pt from the right edge.
        let left: CGFloat = 10 - dx, right: CGFloat = 10
        avatar.frame = NSRect(x: left, y: h - 10 - 50, width: 50, height: 50)
        let textX = left + 50 + 10
        // Name and time centred 17.5 pt from the top.
        let nameMid = h - 17.5
        let timeWidth = ceil(time.fittingSize.width) + 2
        time.frame = NSRect(x: w - right - timeWidth, y: nameMid - 8, width: timeWidth, height: 16)
        // The muted bell right after the name, as in Telegram.
        let nameRoom = max(0, w - right - timeWidth - 4 - textX - (muted.isHidden ? 0 : 15))
        let nameWidth = min(ceil(title.fittingSize.width), nameRoom)
        title.frame = NSRect(x: textX, y: nameMid - 9, width: nameWidth, height: 18)
        if !muted.isHidden {
            muted.frame = NSRect(x: textX + nameWidth + 3, y: nameMid - 7, width: 11, height: 14)
        }

        // Two lines of preview, 16 pt each, the first centred 18.5 pt
        // under the name; badge and pin at the right of the second line.
        let previewTop = nameMid - 18.5 + 8
        let bottomY = previewTop - 32
        var trailing = w - right
        if !badge.isHidden {
            let size = badge.fittingSize
            trailing -= size.width
            badge.frame = NSRect(x: trailing, y: bottomY + (16 - size.height) / 2, width: size.width, height: size.height)
            trailing -= 4
        }
        if !pin.isHidden {
            trailing -= 14
            pin.frame = NSRect(x: trailing, y: bottomY + 1, width: 14, height: 14)
            trailing -= 3
        }
        preview.frame = NSRect(x: textX, y: bottomY, width: max(0, trailing - textX - 2), height: 33)
    }
}

/// A round photo, or initials on a colored circle while there is none.
final class AvatarView: NSView {
    private let image = NSImageView()
    private let initials = NSTextField(labelWithString: "")
    private let symbol = NSImageView()
    private var id: String?
    private var loading: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        image.imageScaling = .scaleProportionallyUpOrDown
        initials.alignment = .center
        initials.textColor = NSColor.labelColor.withAlphaComponent(0.9)
        symbol.contentTintColor = NSColor.labelColor.withAlphaComponent(0.9)
        for v in [initials, symbol, image] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, id: String, isGroup: Bool) {
        self.id = id
        layer?.backgroundColor = NSColor(Palette.tint(for: id)).withAlphaComponent(0.35).cgColor
        let words = title.split(separator: " ").filter { $0.first?.isLetter ?? false }
        let text = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        initials.stringValue = text
        initials.isHidden = text.isEmpty
        symbol.isHidden = !text.isEmpty
        symbol.image = NSImage(systemSymbolName: isGroup ? "person.3.fill" : "person.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: isGroup ? 13 : 17, weight: .regular))
        image.image = AvatarStore.shared.cached(id)
        showPhoto(image.image != nil)
    }

    /// The photo alone, or the placeholder alone: in a translucent toolbar
    /// the one behind would show through.
    private func showPhoto(_ shown: Bool) {
        image.isHidden = !shown
        if shown {
            initials.isHidden = true
            symbol.isHidden = true
        } else {
            initials.isHidden = initials.stringValue.isEmpty
            symbol.isHidden = !initials.stringValue.isEmpty
        }
    }

    /// Shows the cached photo now; fetches it when missing.
    func load(_ id: String, core: TappoCore?, online: Bool) {
        if let cached = AvatarStore.shared.cached(id) {
            image.image = cached
            showPhoto(true)
            return
        }
        loading?.cancel()
        loading = Task { @MainActor [weak self] in
            guard let fetched = await AvatarStore.shared.load(id, core: core, online: online),
                  let self, self.id == id, !Task.isCancelled else { return }
            self.image.image = fetched
            self.showPhoto(true)
        }
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 2
        image.frame = bounds
        symbol.frame = bounds
        initials.font = .systemFont(ofSize: bounds.width * 0.38, weight: .semibold)
        let h = ceil(initials.intrinsicContentSize.height)
        initials.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// The list's avatar, for SwiftUI (the conversation header): same photo,
/// same placeholder.
struct ChatAvatar: NSViewRepresentable {
    let chat: ChatSummary
    let model: AppModel

    func makeNSView(context: Context) -> AvatarView { AvatarView() }

    func updateNSView(_ view: AvatarView, context: Context) {
        view.configure(title: chat.title, id: chat.photoId, isGroup: chat.isGroup)
        view.load(chat.photoId, core: model.core, online: model.connection == .connected)
    }
}

/// The unread count in a colored capsule.
final class BadgeView: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .bold)
        label.textColor = .black
        label.alignment = .center
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ text: String, color: NSColor) {
        label.stringValue = text
        layer?.backgroundColor = color.cgColor
        needsLayout = true
    }

    override var fittingSize: NSSize {
        let s = label.intrinsicContentSize
        return NSSize(width: max(ceil(s.width) + 12, 18), height: 16)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// The list's scroller floats over the rows and leaves no track: with
/// "show scroll bars: always" (a mouse attached) a legacy scroller drew a
/// lighter strip along the sidebar's edge and narrowed the rows.
final class OverlayScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

extension Notification.Name {
    /// Focus the open chat's composer; with a key event as object, type it there too.
    static let typeIntoComposer = Notification.Name("TappoTypeIntoComposer")
}

extension Notification.Name {
    /// The chat already open was clicked in the list (object: its id).
    static let chatReselected = Notification.Name("TappoChatReselected")
}

/// The "Messaggi" heading of the search results, inset like the rows.
private final class HitsHeader: NSTableCellView {
    init(_ label: NSTextField) {
        super.init(frame: .zero)
        label.removeFromSuperview()
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

extension ChatSummary {
    /// Whose photo the chat shows: the community's for its announcements,
    /// as in WhatsApp; its own otherwise.
    var photoId: String { isAnnouncement ? (communityId ?? id) : id }
}
