import AppKit

enum AntigravityOpenAction {
    static let title = "打开应用 ↗"
    static let label = "打开 Antigravity 桌面应用"
    static let help = "仅打开 Antigravity 桌面应用，不定位到此会话。"
}

extension SessionPhase {
    var badge: (title: String, symbol: String, color: NSColor) {
        switch self {
        case .approval: ("等待审批", "hand.raised", BubblePalette.waitingInk)
        case .question: ("等待输入", "questionmark.bubble", BubblePalette.questionInk)
        case .running: ("运行中", "ellipsis.circle", BubblePalette.blueInk)
        case .ended: ("本轮已结束", "stop.circle", BubblePalette.doneInk)
        }
    }

    var dot: NSColor {
        switch self {
        case .approval: .systemOrange
        case .question: .systemYellow
        case .running: .systemBlue
        case .ended: .systemGreen
        }
    }
}

// The leading dot is the highest-priority phase. When there is also running
// work, keep its blue dot next to the running count, even behind an approval.
@MainActor
final class SessionBadgeView: NSView {
    private let count = NSTextField(labelWithString: "")
    private let runningDot = NSImageView()
    private var phase: SessionPhase?
    private var rendering = false

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 50, height: 18))
        isHidden = true
        count.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        count.textColor = BubblePalette.ink
        runningDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        runningDot.contentTintColor = SessionPhase.running.dot
        runningDot.wantsLayer = true
        addSubview(runningDot)
        addSubview(count)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { nil }

    func update(_ sessions: [AgentSession]) {
        phase = sessions.first?.phase
        isHidden = phase == nil
        let running = sessions.count { $0.phase == .running }
        runningDot.isHidden = running == 0
        count.stringValue = String(running > 0 ? running : sessions.count { $0.phase == phase })
        count.sizeToFit()
        count.setFrameOrigin(NSPoint(x: bounds.maxX - 2 - count.frame.width,
                                     y: floor(bounds.midY - count.frame.height / 2)))
        runningDot.frame = NSRect(x: count.frame.minX - 9, y: 5, width: 8, height: 8)
        needsDisplay = true
        updatePulse()
    }

    func setRenderingEnabled(_ enabled: Bool) {
        rendering = enabled
        updatePulse()
    }

    @objc nonisolated private func displayOptionsChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.updatePulse() }
    }

    private func updatePulse() {
        guard let layer = runningDot.layer else { return }
        guard rendering, !runningDot.isHidden, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            layer.removeAnimation(forKey: "pulse")
            return
        }
        guard layer.animation(forKey: "pulse") == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.5
        pulse.duration = 1.1
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: "pulse")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let phase else { return }
        let extra = phase != .running && !runningDot.isHidden
        let x = runningDot.frame.minX - (extra ? 9 : 0)
        let rect = NSRect(x: x - 4, y: 0, width: bounds.width - x + 4, height: bounds.height)
        let pill = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        BubblePalette.paper.setFill()
        pill.fill()
        BubblePalette.rim.setStroke()
        pill.stroke()
        if phase != .running {
            phase.dot.setFill()
            NSBezierPath(ovalIn: NSRect(x: x + 0.5, y: 5.5, width: 7, height: 7)).fill()
        }
    }
}

@MainActor
final class SessionListView: DraggableCardView, NSTableViewDataSource, NSTableViewDelegate {
    private static let identifier = NSUserInterfaceItemIdentifier("session")
    private let title = NSTextField(labelWithString: "Agent 会话")
    private let count = NSTextField(labelWithString: "")
    private let close = CardButton(symbol: "xmark", label: "关闭会话列表")
    private let empty = NSTextField(labelWithString: "暂无会话")
    private let scroll = CardScrollView()
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: identifier)
    private var sessions: [AgentSession] = []
    private var scrollOffsetAfterResize: CGFloat?
    var cardSize = CardSize.compact {
        didSet {
            guard cardSize != oldValue else { return }
            // Keep the same row and fraction of that row in view after the frame changes.
            let offset = scrollOffsetAfterResize ?? scroll.contentView.bounds.minY
            updateRowHeight()
            table.reloadData()
            scrollOffsetAfterResize = offset * cardSize.rowHeight / oldValue.rowHeight
            needsLayout = true
            needsDisplay = true
        }
    }
    var openingKeys: Set<SessionKey> = [] {
        didSet {
            let changed = openingKeys.symmetricDifference(oldValue)
            for (index, row) in sessions.enumerated() where changed.contains(row.key) {
                let button = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? SessionRow
                button?.update(row, opening: openingKeys.contains(row.key))
            }
        }
    }
    var open: ((AgentSession) -> Void)?
    var dismiss: (() -> Void)?

    private var separatorY: CGFloat { bounds.minY + cardSize.separatorY - 2 }
    override var headerFrame: NSRect {
        NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width,
               height: min(bounds.height, separatorY + 1 - bounds.minY))
    }
    override var headerCloseButton: NSView? { close }

    init() {
        let size = CardSize.compact
        super.init(frame: NSRect(x: 0, y: 0, width: size.width, height: size.minimumHeight))
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agent 会话")
        setAccessibilityHelp("拖动会话列表顶部可调整位置")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = BubblePalette.ink
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        count.textColor = BubblePalette.blueInk
        empty.font = .systemFont(ofSize: 13, weight: .medium)
        empty.textColor = BubblePalette.mutedInk
        empty.alignment = .center
        close.target = self
        close.action = #selector(closeList)

        table.style = .plain
        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = NSSize(width: 0, height: 4)
        updateRowHeight()
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.hasVerticalScroller = true
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = table
        [title, count, close, empty, scroll].forEach(addSubview)
    }

    required init?(coder: NSCoder) { nil }

    private func updateRowHeight() {
        table.rowHeight = cardSize.rowHeight - table.intercellSpacing.height
    }

    func update(_ values: [AgentSession], resetScroll: Bool = false) {
        if resetScroll {
            scrollOffsetAfterResize = nil
            table.scroll(.zero)
        }
        count.setAccessibilityLabel("\(values.count) 个会话")
        empty.isHidden = !values.isEmpty
        scroll.isHidden = values.isEmpty
        guard sessions != values else { return }

        // Keep the first visible session anchored when new urgent rows enter above it.
        let y = scrollOffsetAfterResize ?? scroll.contentView.bounds.minY
        let top = Int(y / cardSize.rowHeight)
        let anchor = top > 0 && sessions.indices.contains(top) ? sessions[top].key : nil
        let old = sessions
        sessions = values
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            if old.count != values.count { table.noteNumberOfRowsChanged() }
            let changed = IndexSet(values.indices.filter { !old.indices.contains($0) || old[$0] != values[$0] })
            table.reloadData(forRowIndexes: changed, columnIndexes: [0])
        }
        if let anchor, let index = values.firstIndex(where: { $0.key == anchor }), index != top {
            let offset = y + CGFloat(index - top) * cardSize.rowHeight
            if scrollOffsetAfterResize != nil { scrollOffsetAfterResize = offset }
            else { table.scroll(NSPoint(x: 0, y: offset)) }
        }
        needsLayout = true
    }

    func size(fitting limit: NSSize) -> NSSize {
        let rows = min(CGFloat(sessions.count), 5) * cardSize.rowHeight
        let height = sessions.isEmpty ? cardSize.minimumHeight : cardSize.listBodyTop + rows + cardSize.edgePadding
        return NSSize(width: min(limit.width, cardSize.width), height: min(limit.height, height))
    }

    override func layout() {
        super.layout()
        let size = cardSize
        close.frame = NSRect(x: bounds.width - size.inset - size.closeSize, y: size.headerTop,
                             width: size.closeSize, height: size.closeSize)
        window?.invalidateCursorRects(for: self)
        count.stringValue = bounds.width < 270 ? String(sessions.count) : "\(sessions.count) 个会话"
        count.sizeToFit()
        count.setFrameOrigin(NSPoint(x: close.frame.minX - count.frame.width - size.edgePadding, y: size.headerTop + 5))
        title.frame = NSRect(x: size.inset, y: size.headerTop + 2,
                             width: max(1, count.frame.minX - size.inset - 7), height: 20)
        let body = NSRect(x: size.edgePadding, y: size.listBodyTop, width: max(1, bounds.width - 2 * size.edgePadding),
                          height: max(1, bounds.height - size.listBodyTop - size.edgePadding))
        empty.frame = NSRect(x: body.minX, y: body.midY - 10, width: body.width, height: 20)
        scroll.frame = body
        if column.width != scroll.contentSize.width {
            column.width = scroll.contentSize.width
            table.tile()
        }
        if let offset = scrollOffsetAfterResize {
            scrollOffsetAfterResize = nil
            table.scroll(NSPoint(x: 0, y: offset))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        BubblePalette.drawCard(bounds)
        drawDragHandle()
        BubblePalette.rule.setFill()
        NSRect(x: bounds.minX + cardSize.inset, y: separatorY,
               width: max(0, bounds.width - 2 * cardSize.inset), height: 1).fill()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sessions.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let button = tableView.makeView(withIdentifier: Self.identifier, owner: self) as? SessionRow ?? SessionRow()
        button.identifier = Self.identifier
        button.cardSize = cardSize
        let session = sessions[row]
        button.update(session, opening: openingKeys.contains(session.key))
        button.target = self
        button.action = #selector(openSession(_:))
        return button
    }

    @objc private func openSession(_ row: SessionRow) {
        if let session = row.session { open?(session) }
    }
    @objc private func closeList() { dismiss?() }
}

private final class SessionRow: CardButton {
    private let phase = NSTextField(labelWithString: "")
    private let workspace = NSTextField(labelWithString: "")
    private let name = NSTextField(labelWithString: "")
    private let arrow = NSImageView()
    private let appAction = NSTextField(labelWithString: AntigravityOpenAction.title)
    private var color = NSColor.clear
    private(set) var session: AgentSession?
    var cardSize = CardSize.compact
    override var isFlipped: Bool { true }

    init() {
        super.init(label: "")
        phase.font = .systemFont(ofSize: 11, weight: .medium)
        workspace.font = .systemFont(ofSize: 11)
        workspace.textColor = BubblePalette.mutedInk
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.textColor = BubblePalette.ink
        for label in [name, workspace] {
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
        }
        arrow.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: "打开会话")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        arrow.contentTintColor = BubblePalette.blueInk
        appAction.font = .systemFont(ofSize: 11, weight: .medium)
        appAction.textColor = BubblePalette.blueInk
        appAction.sizeToFit()
        appAction.setAccessibilityElement(false)
        [phase, workspace, name, arrow, appAction].forEach(addSubview)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ session: AgentSession, opening: Bool) {
        self.session = session
        color = session.phase.dot
        if opening { phase.stringValue = "正在打开…" }
        else if session.holdingReminder { phase.stringValue = "AI 核验中" }
        else if let note = session.approvalNote {
            if session.source == .codex {
                phase.stringValue = note.hasPrefix("AI 建议通过") ? "AI 建议通过" : "交回 Codex"
            } else {
                phase.stringValue = note.hasPrefix("AI 建议通过") ? "AI 建议通过 · 待确认" : "需人工审批"
            }
        } else { phase.stringValue = session.phase.badge.title }
        phase.textColor = session.phase.badge.color
        workspace.stringValue = session.contextLabel
        name.stringValue = session.title
        let appOnly = session.source == .antigravity
        arrow.isHidden = appOnly
        appAction.isHidden = !appOnly
        let summary = "\(workspace.stringValue) · \(session.title)"
        let help = appOnly ? AntigravityOpenAction.help : session.approvalNote
        toolTip = help.map { "\(summary)\n\($0)" } ?? summary
        let action = appOnly ? AntigravityOpenAction.label : "打开会话"
        setAccessibilityLabel("\(phase.stringValue)，\(workspace.stringValue)，\(session.title)，\(action)")
        setAccessibilityHelp(help)
        needsLayout = true
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func layout() {
        super.layout()
        let inset = cardSize.rowInset
        let top = cardSize.rowLabelY
        phase.sizeToFit()
        phase.setFrameOrigin(NSPoint(x: inset + 11, y: top))
        arrow.frame = NSRect(x: bounds.width - inset - 19, y: bounds.midY - 9, width: 18, height: 18)
        appAction.setFrameOrigin(NSPoint(x: bounds.width - inset - appAction.frame.width,
                                         y: cardSize.rowTitleY + floor((19 - appAction.frame.height) / 2)))
        let workspaceX = phase.frame.maxX + inset
        let workspaceRight = arrow.isHidden ? bounds.width - inset : arrow.frame.minX - 7
        let titleRight = (appAction.isHidden ? arrow.frame.minX : appAction.frame.minX) - 7
        workspace.frame = NSRect(x: workspaceX, y: top, width: max(1, workspaceRight - workspaceX), height: 16)
        name.frame = NSRect(x: inset, y: cardSize.rowTitleY, width: max(1, titleRight - inset), height: 19)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: cardSize.rowInset + 1, y: cardSize.rowLabelY + 3.5, width: 7, height: 7)).fill()
    }
}
