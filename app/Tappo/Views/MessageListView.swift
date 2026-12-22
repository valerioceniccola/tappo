import AppKit
import SwiftUI

/// The messages of the open chat, in an AppKit table.
///
/// SwiftUI rebuilt every bubble from scratch whenever a chat was opened.
/// Here the table, its scroll view and its cells live on from chat to chat:
/// opening one swaps the rows, the table asks for the few rows on screen,
/// and those reuse cells (each hosting a SwiftUI bubble) that already exist.
struct MessageListView: NSViewRepresentable {
    let chatId: String
    let messages: [ChatMessage]
    let isGroup: Bool
    let model: AppModel
    let onReply: (ChatMessage) -> Void
    /// Called when the top of the loaded messages comes into view.
    let onNearTop: () -> Void
    /// Tells whether the end of the chat is on screen.
    let onBottomChange: (Bool) -> Void
    /// Incremented by the "go to bottom" button.
    let scrollToBottomRequest: Int
    var pinnedIds: Set<String> = []
    /// A message to bring to the middle of the view, with a counter so the
    /// same one can be asked for again.
    var revealRequest: (id: String, count: Int)?
    /// Unread messages when the chat was opened: a "N messaggi non letti"
    /// line goes above them, and the chat opens there.
    var unreadCount = 0
    var onJump: (String) -> Void = { _ in }
    /// Height of the toolbar the list runs under.
    var topInset: CGFloat = 0
    /// Room under the last message for the composer floating over the list.
    var bottomInset: CGFloat = 0

    func makeCoordinator() -> Panes { Panes() }
    typealias Coordinator = Panes

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        context.coordinator.container = container
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        context.coordinator.update(self)
    }

    /// One table per recently opened chat (the last few), kept laid out and
    /// drawn: going back to one of them only shows it again, with nothing
    /// to rebuild. The others are hidden; the oldest are dropped.
    @MainActor
    final class Panes {
        weak var container: NSView?
        private var panes: [(chatId: String, coordinator: ListCoordinator, scroll: NSScrollView)] = []
        private static let kept = 6

        func update(_ view: MessageListView) {
            guard let container else { return }
            if panes.last?.chatId != view.chatId {
                var index = panes.firstIndex { $0.chatId == view.chatId }
                // Opened again with unread messages: start fresh at the unread line.
                if let i = index, view.unreadCount > 0 {
                    panes[i].scroll.removeFromSuperview()
                    panes.remove(at: i)
                    index = nil
                }
                let pane: (chatId: String, coordinator: ListCoordinator, scroll: NSScrollView)
                if let i = index {
                    pane = panes.remove(at: i)
                } else {
                    let coordinator = ListCoordinator()
                    let scroll = Self.makeScroll(coordinator)
                    scroll.frame = container.bounds
                    scroll.autoresizingMask = [.width, .height]
                    scroll.isHidden = true
                    container.addSubview(scroll)
                    pane = (view.chatId, coordinator, scroll)
                }
                panes.append(pane)
                for other in panes.dropLast() where !other.scroll.isHidden { other.scroll.isHidden = true }
                // A kept pane may have been hidden through a window resize:
                // give it the current size before showing it.
                if pane.scroll.frame != container.bounds {
                    pane.scroll.frame = container.bounds
                    pane.scroll.tile()
                }
                pane.scroll.isHidden = false
                while panes.count > Self.kept {
                    panes.removeFirst().scroll.removeFromSuperview()
                }
                if index != nil { pane.coordinator.activated(view) }
            }
            if let scroll = panes.last?.scroll, scroll.contentInsets.top != 10 + view.topInset {
                scroll.contentInsets.top = 10 + view.topInset
                scroll.scrollerInsets.top = view.topInset
            }
            // The last message ~11 pt over the floating field, as in Telegram:
            // the bar's own 10 pt top margin and the tail's drop are part of it.
            // Owner's screenshot: the gap over the field as wide as the one
            // between two bubbles (~11.5 pt; it was ~8.5).
            let bottom = view.bottomInset > 0 ? max(view.bottomInset - 7, 10) : 10
            if let pane = panes.last, pane.scroll.contentInsets.bottom != bottom {
                // Growing bar: the bottom stays the bottom.
                let wasAtBottom = pane.coordinator.isAtBottom
                pane.scroll.contentInsets.bottom = bottom
                // The scroller runs to the window's bottom, under the glass.
                pane.scroll.scrollerInsets.bottom = -bottom
                if wasAtBottom { pane.coordinator.stickToBottom() }
            }
            panes.last?.coordinator.update(view)
        }

        private static func makeScroll(_ coordinator: ListCoordinator) -> NSScrollView {
            let table = NSTableView()
            table.headerView = nil
            table.style = .plain
            table.backgroundColor = .clear
            table.selectionHighlightStyle = .none
            // 5 pt between bubbles of one sender, as in Messages.
            table.intercellSpacing = NSSize(width: 0, height: 5)
            table.rowHeight = 40
            table.gridStyleMask = []
            table.focusRingType = .none
            table.allowsColumnSelection = false
            table.allowsTypeSelect = false
            let column = NSTableColumn(identifier: .init("message"))
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            table.dataSource = coordinator
            table.delegate = coordinator

            let scroll = NSScrollView()
            scroll.documentView = table
            scroll.drawsBackground = false
            scroll.contentView.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                coordinator, selector: #selector(ListCoordinator.scrolled),
                name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            coordinator.table = table
            coordinator.scroll = scroll
            return scroll
        }
    }

    // MARK: - ListCoordinator

    @MainActor
    final class ListCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        enum Row: Equatable {
            case day(String)
            case unread(Int)
            case message(ChatMessage, showSender: Bool)
            case album([ChatMessage], showSender: Bool)

            var messageId: String? {
                switch self {
                case .message(let m, _): return m.id
                case .album(let ms, _): return ms.last?.id
                default: return nil
                }
            }

            /// Whether this row shows that message (an album shows several).
            func holds(_ id: String) -> Bool {
                switch self {
                case .message(let m, _): return m.id == id
                case .album(let ms, _): return ms.contains { $0.id == id }
                default: return false
                }
            }
        }

        weak var table: NSTableView?
        weak var scroll: NSScrollView?
        private var rows: [Row] = []
        private var chatId: String?
        private var parent: MessageListView?
        private var atBottom = true
        var isAtBottom: Bool { atBottom }
        func stickToBottom() { scrollToBottom() }
        private var scrollRequest = 0
        private var askedForOlder = false
        private var pinnedIds: Set<String> = []
        private var revealCount = 0
        private var unread = 0
        /// Text cells kept alive: the table lets go of the ones it is not
        /// showing, and making one costs more than configuring it.
        private var spareTextCells: [NativeTextCell] = []

        /// Shown again after another chat: the conversation learns whether
        /// the end is on screen, as the table was left.
        func activated(_ view: MessageListView) {
            let bottom = atBottom
            DispatchQueue.main.async { view.onBottomChange(bottom) }
        }

        func update(_ view: MessageListView) {
            #if DEBUG
            Bench.mark("update")
            defer { Bench.mark("updated") }
            #endif
            parent = view
            guard let table else { return }
            // Just after switching chat, for one update, the messages are
            // still the previous chat's: wait for the new ones.
            if let first = view.messages.first, first.chatId != view.chatId { return }
            if view.chatId != chatId { unread = view.unreadCount }
            let newRows = Self.rows(for: view.messages, unread: unread)
            let oldRows = rows

            if view.chatId != chatId {
                chatId = view.chatId
                rows = newRows
                askedForOlder = false
                #if DEBUG
                Bench.mark("reload")
                #endif
                // Without its scroller during the switch, the overlay one does
                // not flash in for a second over the new chat.
                scroll?.hasVerticalScroller = false
                table.reloadData()
                #if DEBUG
                Bench.mark("reloaded")
                #endif
                if let line = rows.firstIndex(where: { if case .unread = $0 { return true } else { return false } }) {
                    // Open at the first unread message, as WhatsApp does,
                    // even when it is the first of the page (more unread
                    // than one page went to the bottom instead).
                    scrollToRow(line)
                } else {
                    scrollToBottom()
                }
                DispatchQueue.main.async { [weak scroll] in scroll?.hasVerticalScroller = true }
                prewarmSoon(view.model, width: rowWidth(table))
            } else if newRows == oldRows {
                // Nothing to do.
            } else if newRows.map(\.messageId) == oldRows.map(\.messageId) {
                // Same messages, some changed (status, reactions, media…).
                // A photo loading above must not move what is being read:
                // the place stays put unless the end was on screen.
                let changed = IndexSet(newRows.indices.filter { newRows[$0] != oldRows[$0] })
                let apply = {
                    self.rows = newRows
                    table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
                    table.noteHeightOfRows(withIndexesChanged: changed)
                }
                if atBottom {
                    apply()
                    scrollToBottom()
                } else {
                    keepingPosition(apply)
                }
            } else if let firstOld = oldRows.lazy.compactMap(\.messageId).first,
                      let index = newRows.firstIndex(where: { $0.messageId == firstOld }), index > 0,
                      newRows.last?.messageId == oldRows.last?.messageId {
                // Older messages arrived on top: keep what was on screen in place.
                keepingPosition { rows = newRows; table.reloadData() }
                askedForOlder = false
            } else {
                let lastWasMine: Bool = {
                    if case .message(let m, _) = newRows.last { return m.fromMe }
                    return false
                }()
                let follow = atBottom || (lastWasMine && newRows.last?.messageId != oldRows.last?.messageId)
                rows = newRows
                if follow {
                    table.reloadData()
                    scrollToBottom()
                } else {
                    keepingPosition { table.reloadData() }
                }
            }

            if pinnedIds != view.pinnedIds {
                pinnedIds = view.pinnedIds
                table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<rows.count), columnIndexes: IndexSet(integer: 0))
            }
            if let reveal = view.revealRequest, reveal.count != revealCount {
                revealCount = reveal.count
                if let row = rows.firstIndex(where: { $0.holds(reveal.id) }), let scroll {
                    let rect = table.rect(ofRow: row)
                    let clip = scroll.contentView
                    // Centred, but never past the end: a message near the bottom
                    // scrolled beyond it and the list jumped back (the glitch).
                    let bottom = max(table.frame.height - clip.bounds.height + scroll.contentInsets.bottom,
                                     -scroll.contentInsets.top)
                    // Already on screen (under the bars): only the highlight, no scroll.
                    let visible = NSRect(x: 0, y: clip.bounds.minY + scroll.contentInsets.top,
                                         width: clip.bounds.width,
                                         height: clip.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom)
                    if !visible.contains(NSRect(x: 0, y: rect.minY, width: 1, height: rect.height)) {
                        let y = min(max(rect.midY - clip.bounds.height / 2, -scroll.contentInsets.top), bottom)
                        clip.scroll(to: NSPoint(x: 0, y: y))
                        scroll.reflectScrolledClipView(clip)
                        setBottom(clip.bounds.maxY >= table.frame.height - 24)
                    }
                    if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) {
                        cell.wantsLayer = true
                        // Fades in quickly, stays, fades out softly: never a hard on/off.
                        let on = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                        let off = NSColor.controlAccentColor.withAlphaComponent(0).cgColor
                        let flash = CAKeyframeAnimation(keyPath: "backgroundColor")
                        flash.values = [off, on, on, off]
                        flash.keyTimes = [0, 0.09, 0.66, 1]   // 0.15 s in, held, 0.55 s out
                        flash.duration = 1.65
                        flash.timingFunctions = [CAMediaTimingFunction(name: .easeOut),
                                                 CAMediaTimingFunction(name: .linear),
                                                 CAMediaTimingFunction(name: .easeInEaseOut)]
                        cell.layer?.removeAnimation(forKey: "flash")
                        cell.layer?.backgroundColor = nil
                        cell.layer?.add(flash, forKey: "flash")
                    }
                }
            }
            if view.scrollToBottomRequest != scrollRequest {
                scrollRequest = view.scrollToBottomRequest
                scrollToBottom()
            }
        }

        /// Day separators between messages, and whether to name the sender.
        static func rows(for messages: [ChatMessage], unread: Int = 0) -> [Row] {
            var rows: [Row] = []
            rows.reserveCapacity(messages.count + 8)
            // The first unread: the unread-th incoming message from the end.
            var firstUnread: String?
            if unread > 0 {
                var seen = 0
                for message in messages.reversed() where !message.fromMe {
                    seen += 1
                    if seen == unread { firstUnread = message.id; break }
                }
                if seen < unread { firstUnread = messages.first?.id }
            }
            var previous: ChatMessage?
            var index = 0
            while index < messages.count {
                let message = messages[index]
                if message.id == firstUnread {
                    rows.append(.unread(unread))
                }
                let newDay = previous.map { !Self.sameDay($0.timestamp, message.timestamp) } ?? true
                if newDay { rows.append(.day(Formatters.dayHeader(message.timestamp))) }
                // As in Messages, a pause also starts a new run (and so a tail).
                let pause = previous.map { message.timestamp - $0.timestamp > Self.runPause } ?? false
                let showSender = newDay || pause || previous?.senderId != message.senderId || previous?.kind == .system
                // An album: 4+ photos in a row, not split by the unread line or a new day.
                var end = index + 1
                while end < messages.count, AlbumView.groupable(messages[end], after: messages[end - 1]),
                      messages[end].id != firstUnread, Self.sameDay(messages[end].timestamp, message.timestamp) {
                    end += 1
                }
                if end - index >= 4 {
                    rows.append(.album(Array(messages[index..<end]), showSender: showSender))
                    previous = messages[end - 1]
                    index = end
                    continue
                }
                rows.append(.message(message, showSender: showSender))
                previous = message
                index += 1
            }
            return rows
        }

        private static func sameDay(_ a: Int64, _ b: Int64) -> Bool {
            Calendar.current.isDate(Date(timeIntervalSince1970: TimeInterval(a)),
                                    inSameDayAs: Date(timeIntervalSince1970: TimeInterval(b)))
        }

        private func scrollToRow(_ row: Int) {
            guard let table, let scroll, !rows.isEmpty else { return }
            // As in scrollToBottom: geometry from the heights alone, so no
            // cell is laid out at the old position first.
            let clip = scroll.contentView
            let contentHeight = table.rect(ofRow: rows.count - 1).maxY
            if table.frame.height < contentHeight { table.setFrameSize(NSSize(width: table.frame.width, height: contentHeight)) }
            // Just under the header and toolbar, which the content runs beneath.
            let y = min(table.rect(ofRow: row).minY - scroll.contentInsets.top - 8,
                        contentHeight - clip.bounds.height + scroll.contentInsets.bottom)
            clip.scroll(to: NSPoint(x: 0, y: max(y, -scroll.contentInsets.top)))
            scroll.reflectScrolledClipView(clip)
            setBottom(clip.bounds.maxY >= table.frame.height - 24)
        }

        private func scrollToBottom() {
            guard let table, let scroll, !rows.isEmpty else { return }
            // Row geometry comes from the heights alone: no cell is made for
            // the old scroll position before moving.
            let clip = scroll.contentView
            let contentHeight = table.rect(ofRow: rows.count - 1).maxY
            if table.frame.height < contentHeight { table.setFrameSize(NSSize(width: table.frame.width, height: contentHeight)) }
            let y = max(contentHeight - clip.bounds.height + scroll.contentInsets.bottom, -scroll.contentInsets.top)
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            setBottom(true)
        }

        /// Runs `change` and puts the first visible message back where it was.
        private func keepingPosition(_ change: () -> Void) {
            guard let table, let scroll else { change(); return }
            let clip = scroll.contentView
            let visible = table.rows(in: clip.bounds)
            var anchor: (id: String, offset: CGFloat)?
            for row in visible.location..<(visible.location + visible.length) where row < rows.count {
                if let id = rows[row].messageId {
                    anchor = (id, table.rect(ofRow: row).minY - clip.bounds.minY)
                    break
                }
            }
            change()
            guard let anchor, let row = rows.firstIndex(where: { $0.messageId == anchor.id }) else { return }
            table.scrollRowToVisible(row)
            table.layoutSubtreeIfNeeded()
            clip.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY - anchor.offset))
            scroll.reflectScrolledClipView(clip)
        }

        @objc func scrolled() {
            // Cells moved under a still mouse get no "exited": drop the
            // buttons of the one no longer under it.
            NativeTextCell.recheckHover()
            NotificationCenter.default.post(name: .bubbleHover, object: nil)
            guard let table, let scroll else { return }
            let clip = scroll.contentView.bounds
            setBottom(clip.maxY >= table.frame.height - 24)
            if clip.minY < 400 && !askedForOlder && !rows.isEmpty {
                askedForOlder = true
                DispatchQueue.main.async { [weak self] in self?.parent?.onNearTop() }
            }
        }

        private func setBottom(_ value: Bool) {
            guard value != atBottom else { return }
            atBottom = value
            let parent = parent
            DispatchQueue.main.async { parent?.onBottomChange(value) }
        }

        // MARK: Table

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row < rows.count, let parent else { return nil }
            if let line = lineContent(rows[row]) {
                let id = NSUserInterfaceItemIdentifier("line")
                let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NativeLineCell) ?? {
                    let cell = NativeLineCell()
                    cell.identifier = id
                    return cell
                }()
                cell.configure(line.text, style: line.style)
                return cell
            }
            if case .message(let message, let showSender) = rows[row], NativeBubble.handles(message) {
                #if DEBUG
                Bench.count("native")
                #endif
                let id = NSUserInterfaceItemIdentifier("text")
                let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NativeTextCell)
                    ?? spareTextCells.first { $0.superview == nil }
                    ?? {
                        let cell = NativeTextCell()
                        cell.identifier = id
                        if spareTextCells.count < 60 { spareTextCells.append(cell) }
                        return cell
                    }()
                let onReply = parent.onReply
                var context = NativeTextCell.Context(
                    model: parent.model, isGroup: parent.isGroup, pinned: pinnedIds.contains(message.id),
                    onReply: { onReply(message) }, onJump: parent.onJump)
                context.tail = endsRun(at: row)
                cell.configure(message, showSender: showSender, context: context)
                return cell
            }
            let id = NSUserInterfaceItemIdentifier("cell")
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? HostingCell) ?? {
                let cell = HostingCell()
                cell.identifier = id
                return cell
            }()
            #if DEBUG
            Bench.count("hosted")
            #endif
            cell.show(content(rows[row], parent, width: rowWidth(tableView)))
            return cell
        }

        /// Rows drawn as a centered line: days, unread count, group events.
        private func lineContent(_ row: Row) -> (text: String, style: NativeLineCell.Style)? {
            switch row {
            case .day(let text): return (text, .pill)
            case .unread(let n): return (n == 1 ? "1 messaggio non letto" : "\(n) messaggi non letti", .unread)
            case .message(let m, _) where m.kind == .system: return (m.text ?? "", .pill)
            default: return nil
            }
        }

        private func rowWidth(_ tableView: NSTableView) -> CGFloat {
            (tableView.tableColumns.first?.width ?? tableView.bounds.width).rounded()
        }

        private func content(_ row: Row, _ parent: MessageListView, width: CGFloat) -> AnyView {
            switch row {
            case .day(let text):
                return AnyView(DayHeader(text: text).frame(maxWidth: .infinity))
            case .unread(let count):
                return AnyView(
                    Text(count == 1 ? "1 messaggio non letto" : "\(count) messaggi non letti")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .background(Palette.incoming.opacity(0.8))
                        .padding(.vertical, 6)
                )
            case .message(let message, _) where message.kind == .system:
                return AnyView(
                    DayHeader(text: message.text ?? "")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                        .frame(maxWidth: .infinity)
                )
            case .album(let messages, let showSender):
                return AnyView(
                    AlbumView(messages: messages, isGroup: parent.isGroup, showSender: showSender)
                        .id(messages[0].id)
                        .padding(.horizontal, NativeBubble.sideMargin)
                        // The width the row was measured at (the cells ignore
                        // the window's safe area, so this matches the cell).
                        .frame(width: width)
                        .environment(parent.model)
                )
            case .message(let message, let showSender):
                let onReply = parent.onReply
                return AnyView(
                    MessageBubble(message: message, isGroup: parent.isGroup, showSender: showSender,
                                  onReply: { onReply(message) })
                        .id(message.id)
                        .environment(\.pinnedIds, pinnedIds)
                        .environment(\.jumpToMessage, JumpAction(run: parent.onJump))
                        .environment(\.bubbleMaxWidth, max((width - 32) * 0.7, 120))
                        // The cells are hosted outside the window's tree:
                        // tags open the person's chat here, never in macOS.
                        .environment(\.openURL, OpenURLAction { url in
                            guard url.scheme == MessageFormatter.tagScheme else { return .systemAction }
                            TagLink.open(url)
                            return .handled
                        })
                        .padding(.horizontal, NativeBubble.sideMargin)
                        // The width the row was measured at (the cells ignore
                        // the window's safe area, so this matches the cell).
                        .frame(width: width)
                        .environment(parent.model)
                )
            }
        }

        // MARK: Heights

        /// Measured once per row content and width, then remembered: a
        /// reopened chat is laid out without measuring anything.
        private static var heights: [String: CGFloat] = [:]
        private lazy var sizer = NSHostingController(rootView: AnyView(EmptyView()))

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard row < rows.count, let parent else { return 40 }
            return height(of: rows, at: row, width: rowWidth(tableView), isGroup: parent.isGroup) { [self] in
                sizer.rootView = content(rows[row], parent, width: rowWidth(tableView))
                let size = sizer.sizeThatFits(in: CGSize(width: rowWidth(tableView), height: .greatestFiniteMagnitude))
                return max(ceil(size.height), 1)
            } ?? 40
        }

        /// A row's height, remembered by content and width. Rows the native
        /// cells cannot draw are measured by `hosted`; with none, they are
        /// skipped (nil) and measured when shown.
        private func height(of rows: [Row], at row: Int, width: CGFloat, isGroup: Bool,
                            hosted: (() -> CGFloat)?) -> CGFloat? {
            let key: String
            if let line = lineContent(rows[row]) {
                if case .message = rows[row] {
                    return NativeLineCell.height(line.text, style: line.style, width: width)
                }
                return 38
            }
            switch rows[row] {
            case .day, .unread: return 38
            case .album(let ms, let showSender):
                key = "album|\(ms.map(\.id).joined(separator: ","))|\(ms.last?.status ?? .pending)|\(showSender)|\(isGroup)|\(Int(width))"
            case .message(let m, let showSender):
                key = "\(m.id)|\(m.text?.count ?? 0)|\(m.edited)|\(m.deleted)|\(m.reactions)|\(m.status)|\(m.media?.cachedPath != nil)|\(m.linkPreview != nil)|\(m.starred)|\(m.forwarded)|\(m.replyPreview?.count ?? -1)|\(showSender)|\(isGroup)|\(Int(width))|\(UserDefaults.standard.double(forKey: Prefs.textSize))|\(Self.endsRun(rows, at: row))"
            }
            if let known = Self.heights[key] { return known }
            #if DEBUG
            Bench.count("measured")
            #endif
            let height: CGFloat
            if case .message(let m, let showSender) = rows[row], NativeBubble.handles(m) {
                height = NativeBubble.layout(m, showSender: showSender, isGroup: isGroup, width: width).height
                    + (Self.endsRun(rows, at: row) ? 5 : 0)
            } else if let hosted {
                height = hosted()
            } else {
                return nil
            }
            if Self.heights.count > 4000 { Self.heights.removeAll(keepingCapacity: true) }
            Self.heights[key] = height
            return height
        }

        /// Seconds between two messages of one sender that start a new run.
        static let runPause: Int64 = 180

        /// Whether the message at `row` is the last of its sender's run.
        private func endsRun(at row: Int) -> Bool { Self.endsRun(rows, at: row) }

        // MARK: Prewarm

        private var prewarmGeneration = 0

        /// Once the switch is drawn and the app is idle, loads the first
        /// page of the chats at the top of the list and measures their rows,
        /// one chat per turn of the main loop: opening one of them then costs
        /// what reopening does. Only pages and heights are kept, no views.
        private func prewarmSoon(_ model: AppModel, width: CGFloat) {
            prewarmGeneration += 1
            let generation = prewarmGeneration
            let current = chatId
            let chats = model.chats.prefix(Prewarm.count).filter { $0.id != current }
            func step(_ index: Int) {
                guard generation == prewarmGeneration, index < chats.count, let core = model.core else { return }
                let chat = chats[index]
                let page = FirstPages.page(chat.id, revision: model.revision(of: chat.id)) {
                    (try? core.messages(chatId: chat.id, beforeTimestamp: nil, limit: 25)) ?? []
                }
                let rows = Self.rows(for: page, unread: Int(chat.unreadCount))
                for row in rows.indices {
                    _ = height(of: rows, at: row, width: width, isGroup: chat.isGroup, hosted: nil)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { step(index + 1) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { step(0) }
        }

        private static func endsRun(_ rows: [Row], at row: Int) -> Bool {
            guard row + 1 < rows.count else { return true }
            switch rows[row + 1] {
            case .message(_, let showSender), .album(_, let showSender): return showSender
            default: return true
            }
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard let table, !rows.isEmpty else { return }
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            // SwiftUI rows were built for the old width: rebuild the visible ones.
            let visible = table.rows(in: table.visibleRect)
            if visible.length > 0 {
                table.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<NSMaxRange(visible)),
                                 columnIndexes: IndexSet(integer: 0))
            }
        }
    }
}

/// A reusable table cell showing one SwiftUI view.
private final class HostingCell: NSTableCellView {
    private let host = NSHostingView(rootView: AnyView(EmptyView()))

    override init(frame: NSRect) {
        super.init(frame: frame)
        host.sizingOptions = []
        // The cell lies under the toolbar and beside the sidebar's glass;
        // without this SwiftUI pads it by the window's safe area, which
        // shifted bubbles under the sidebar and left empty gaps.
        host.safeAreaRegions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ view: AnyView) { host.rootView = view }
}

struct DayHeader: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Palette.incoming))
            .padding(.vertical, 8)
    }
}
