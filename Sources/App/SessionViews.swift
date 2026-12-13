import AppKit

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

    func update(_ sessions: [DSHSession]) {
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
final class SessionListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private static let top: CGFloat = 55
    private static let bottom: CGFloat = 12
    private static let rowHeight: CGFloat = 58
    private static let identifier = NSUserInterfaceItemIdentifier("session")
    private let title = NSTextField(labelWithString: "DeepSeek Harness")
    private let count = NSTextField(labelWithString: "")
    private let close = CardButton(symbol: "xmark", label: "关闭会话列表")
    private let empty = NSTextField(labelWithString: "")
    private let scroll = CardScrollView()
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: identifier)
    private var sessions: [DSHSession] = []
    var openingID: String? {
        didSet {
            guard openingID != oldValue else { return }
            for (index, row) in sessions.enumerated() where row.id == openingID || row.id == oldValue {
                let button = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? SessionRow
                button?.update(row, opening: row.id == openingID)
            }
        }
    }
    var open: ((String) -> Void)?
    var dismiss: (() -> Void)?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: PetBubbleView.preferredWidth, height: PetBubbleView.minimumHeight))
        setAccessibilityRole(.group)
        setAccessibilityLabel("DeepSeek Harness 会话")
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
        table.rowHeight = Self.rowHeight - table.intercellSpacing.height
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

    func update(_ values: [DSHSession], connected: Bool, resetScroll: Bool = false) {
        if resetScroll { table.scroll(.zero) }
        count.setAccessibilityLabel("\(values.count) 个会话")
        empty.stringValue = connected ? "当前空闲，暂无会话" : "尚未连接 DeepSeek Harness"
        empty.isHidden = !values.isEmpty
        scroll.isHidden = values.isEmpty
        guard sessions != values else { return }

        // Keep the first visible session anchored when new urgent rows enter above it.
        let y = scroll.contentView.bounds.minY
        let top = Int(y / Self.rowHeight)
        let anchor = top > 0 && sessions.indices.contains(top) ? sessions[top].id : nil
        let old = sessions
        sessions = values
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            if old.count != values.count { table.noteNumberOfRowsChanged() }
            let changed = IndexSet(values.indices.filter { !old.indices.contains($0) || old[$0] != values[$0] })
            table.reloadData(forRowIndexes: changed, columnIndexes: [0])
        }
        if let anchor, let index = values.firstIndex(where: { $0.id == anchor }), index != top {
            table.scroll(NSPoint(x: 0, y: y + CGFloat(index - top) * Self.rowHeight))
        }
        needsLayout = true
    }

    func size(fitting limit: NSSize) -> NSSize {
        let rows = min(CGFloat(sessions.count), 5) * Self.rowHeight
        let height = sessions.isEmpty ? PetBubbleView.minimumHeight : Self.top + rows + Self.bottom
        return NSSize(width: limit.width, height: min(limit.height, height))
    }

    override func layout() {
        super.layout()
        close.frame = NSRect(x: bounds.width - 39, y: 12, width: 24, height: 24)
        count.stringValue = bounds.width < 270 ? String(sessions.count) : "\(sessions.count) 个会话"
        count.sizeToFit()
        count.setFrameOrigin(NSPoint(x: close.frame.minX - count.frame.width - 12, y: 17))
        title.frame = NSRect(x: 15, y: 14, width: count.frame.minX - 22, height: 20)
        let body = NSRect(x: 12, y: Self.top, width: bounds.width - 24,
                          height: max(1, bounds.height - Self.top - Self.bottom))
        empty.frame = NSRect(x: body.minX, y: body.midY - 10, width: body.width, height: 20)
        scroll.frame = body
        if column.width != scroll.contentSize.width {
            column.width = scroll.contentSize.width
            table.tile()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        BubblePalette.drawCard(bounds)
        BubblePalette.rule.setFill()
        NSRect(x: 15, y: 47, width: bounds.width - 30, height: 1).fill()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sessions.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let button = tableView.makeView(withIdentifier: Self.identifier, owner: self) as? SessionRow ?? SessionRow()
        button.identifier = Self.identifier
        button.update(sessions[row], opening: sessions[row].id == openingID)
        button.target = self
        button.action = #selector(openSession(_:))
        return button
    }

    @objc private func openSession(_ row: SessionRow) { open?(row.sessionID) }
    @objc private func closeList() { dismiss?() }
}

private final class SessionRow: CardButton {
    private let phase = NSTextField(labelWithString: "")
    private let workspace = NSTextField(labelWithString: "")
    private let name = NSTextField(labelWithString: "")
    private let arrow = NSImageView()
    private var color = NSColor.clear
    private(set) var sessionID = ""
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
        [phase, workspace, name, arrow].forEach(addSubview)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ session: DSHSession, opening: Bool) {
        sessionID = session.id
        color = session.phase.dot
        phase.stringValue = opening ? "正在打开…" : session.phase.badge.title
        phase.textColor = session.phase.badge.color
        workspace.stringValue = (session.workspace as NSString).lastPathComponent
        name.stringValue = session.title
        toolTip = "\(workspace.stringValue) · \(session.title)"
        setAccessibilityLabel("\(phase.stringValue)，\(workspace.stringValue)，\(session.title)，打开会话")
        needsLayout = true
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func layout() {
        super.layout()
        phase.sizeToFit()
        phase.setFrameOrigin(NSPoint(x: 21, y: 8))
        workspace.frame = NSRect(x: phase.frame.maxX + 10, y: 8,
                                 width: max(1, bounds.width - phase.frame.maxX - 46), height: 16)
        name.frame = NSRect(x: 10, y: 26, width: max(1, bounds.width - 46), height: 19)
        arrow.frame = NSRect(x: bounds.width - 29, y: bounds.midY - 9, width: 18, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 11, y: 11.5, width: 7, height: 7)).fill()
    }
}
