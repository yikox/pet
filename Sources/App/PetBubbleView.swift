import AppKit

enum CardSize: String, CaseIterable {
    case compact, medium, original

    var title: String {
        switch self {
        case .compact: "紧凑"
        case .medium: "适中"
        case .original: "原始"
        }
    }

    // Tighten the original layout in two steps without changing the fonts or speech tail.
    private var step: CGFloat {
        switch self {
        case .compact: 2
        case .medium: 1
        case .original: 0
        }
    }

    static let minimumWidth: CGFloat = 250
    var width: CGFloat { 344 - 32 * step }
    var minimumHeight: CGFloat { 144 - 16 * step }
    var inset: CGFloat { 15 - 2 * step }
    var edgePadding: CGFloat { 12 - step }
    var headerTop: CGFloat { 12 - 2 * step }
    var headerGap: CGFloat { 10 - step }
    var separatorY: CGFloat { 49 - 5 * step }
    var closeSize: CGFloat { 24 - step }

    var bubbleIconSize: CGFloat { 28 - 2 * step }
    var bubbleBodyTop: CGFloat { separatorY + 10 - 2 * step }
    var footerGap: CGFloat { 11 - 2 * step }
    var footerHeight: CGFloat { 26 - 2 * step }
    var bubbleChromeHeight: CGFloat { bubbleBodyTop + footerGap + footerHeight + edgePadding }
    var arrowWidth: CGFloat { 25 - 2 * step }
    var expandWidth: CGFloat { 48 - 4 * step }
    func actionWidth(linked: Bool) -> CGFloat { (linked ? 74 : 64) - 2 * step }

    var listBodyTop: CGFloat { separatorY + 6 - step }
    var rowHeight: CGFloat { 58 - 5 * step }
    var rowInset: CGFloat { 10 - step }
    var rowLabelY: CGFloat { 8 - step }
    var rowTitleY: CGFloat { 26 - 2 * step }
}

@MainActor
final class PetBubbleView: DraggableCardView {
    private static let font = NSFont.systemFont(ofSize: 13)
    private static let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font)) + 2

    var cardSize = CardSize.compact {
        didSet {
            guard cardSize != oldValue else { return }
            needsLayout = true
            needsDisplay = true
        }
    }
    var navigate: ((Int) -> Void)?
    var dismiss: (() -> Void)?
    var open: ((AgentSession) -> Void)?
    var resized: (() -> Void)?
    var openingKeys: Set<SessionKey> = [] {
        didSet { if openingKeys != oldValue { needsLayout = true } }
    }

    private let source = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")
    private let timestamp = NSTextField(labelWithString: "")
    private var cardFrame = NSRect.zero
    private var cardCenter = NSPoint.zero
    private var pointer: NSBezierPath?
    private let icon = NSImageView()
    private let preview = NSTextField(wrappingLabelWithString: "")
    private let scroll = CardScrollView()
    private let readingText = NSTextView(frame: .zero)
    private let previous = CardButton(symbol: "chevron.left", label: "上一条提醒")
    private let next = CardButton(symbol: "chevron.right", label: "下一条提醒")
    private let expand = CardButton(label: "展开")
    private let done = CardButton(label: "知道了", prominent: true)
    private let close = CardButton(symbol: "xmark", label: "关闭这条提醒")
    private let jump = CardButton(label: "打开会话 ↗", prominent: true)
    private let bodyLink = CardButton(label: "打开会话")
    private var message: PetMessage?
    private var total = 0
    private var expanded = false
    private var canExpand = false
    private var body = NSAttributedString(string: "")
    private var heights: [CGFloat: CGFloat] = [:]
    private var resetScroll = false
    private var stackDepth: Int { max(0, min(2, total - 1)) }
    private var stackHeight: CGFloat { CGFloat(stackDepth * 4) }

    init() {
        let size = CardSize.compact
        super.init(frame: NSRect(x: 0, y: 0, width: size.width, height: size.minimumHeight))
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pet 提醒")
        setAccessibilityHelp("拖动提醒顶部可调整位置")

        source.font = .systemFont(ofSize: 13, weight: .semibold)
        source.textColor = BubblePalette.ink
        source.lineBreakMode = .byTruncatingTail
        status.font = .systemFont(ofSize: 11, weight: .medium)
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        count.textColor = BubblePalette.mutedInk
        count.alignment = .center
        timestamp.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timestamp.textColor = BubblePalette.mutedInk
        timestamp.alignment = .right
        icon.imageScaling = .scaleNone
        preview.maximumNumberOfLines = 3
        preview.lineBreakMode = .byWordWrapping
        preview.cell?.truncatesLastVisibleLine = true

        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        readingText.isEditable = false
        readingText.isSelectable = false
        readingText.drawsBackground = false
        readingText.isVerticallyResizable = true
        readingText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        readingText.textContainerInset = .zero
        readingText.textContainer?.size = NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude)
        readingText.textContainer?.widthTracksTextView = true
        readingText.textContainer?.lineFragmentPadding = 0
        scroll.documentView = readingText

        previous.target = self
        previous.action = #selector(moveBack)
        next.target = self
        next.action = #selector(nextMessage)
        expand.target = self
        expand.action = #selector(toggleExpanded)
        done.target = self
        done.action = #selector(dismissCurrent)
        close.target = self
        close.action = #selector(dismissCurrent)
        bodyLink.isTransparent = true
        bodyLink.setAccessibilityElement(false)
        for button in [jump, bodyLink] {
            button.target = self
            button.action = #selector(openSession)
        }
        [source, status, count, timestamp, icon, preview, scroll, previous, next, expand, done, close, jump]
            .forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ value: PetMessage, position: Int, total: Int) {
        // A new session event replaces the reminder; a late title for the same event does not.
        if message?.id != value.id || message?.session?.key != value.session?.key
            || message?.session?.event != value.session?.event || (value.session == nil && message != value) {
            cancelMove()
        }
        if message?.id != value.id {
            expanded = false
            resetScroll = true
        }
        if message?.createdAt != value.createdAt {
            timestamp.stringValue = value.createdAt.formatted(date: .omitted, time: .shortened)
            timestamp.toolTip = value.createdAt.formatted(date: .abbreviated, time: .shortened)
        }
        if message?.text != value.text {
            resetScroll = true
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 2
            paragraph.lineBreakMode = .byWordWrapping
            body = NSAttributedString(string: value.text, attributes: [
                .font: Self.font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
            ])
            heights.removeAll()
            preview.attributedStringValue = body
            readingText.textStorage?.setAttributedString(body)
        }
        if message?.source != value.source {
            source.stringValue = value.source.isEmpty ? "本地提醒" : value.source
            source.toolTip = source.stringValue
        }
        if message?.kind != value.kind || message?.session?.phase != value.session?.phase {
            let badge = value.session?.phase.badge ?? value.kind.badge
            status.stringValue = badge.title
            status.textColor = badge.color
            icon.image = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
            icon.contentTintColor = badge.color
        }
        message = value
        self.total = total
        count.stringValue = "\(position)/\(total)"
        count.setAccessibilityLabel("第 \(position) 条，共 \(total) 条")
        needsLayout = true
        needsDisplay = true
    }

    private func textHeight(at width: CGFloat) -> CGFloat {
        let width = max(1, width.rounded(.down))
        if let height = heights[width] { return height }
        let rect = body.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading])
        let height = max(Self.lineHeight, ceil(rect.height) + 2)
        heights[width] = height
        return height
    }

    func size(fitting limit: NSSize) -> NSSize {
        let width = min(limit.width, cardSize.width)
        let chrome = cardSize.bubbleChromeHeight
        let natural = textHeight(at: width - 2 * cardSize.inset - 4)
        let available = max(0, limit.height - chrome - stackHeight)
        let collapsed = min(natural, available, 3 * Self.lineHeight + 2)
        canExpand = natural > collapsed
        // With no extra vertical space, expansion still exposes a scrollable reader.
        let height = expanded ? min(natural, available, 245) : collapsed
        return NSSize(width: width, height: min(limit.height, chrome + height + stackHeight))
    }

    // Only the little speech tail extends into the gap between the two windows.
    func panelFrame(for card: NSRect, pointingAt pet: NSRect) -> NSRect {
        let reach: CGFloat = 10
        let across: CGFloat = pet.midX >= card.midX ? 1 : -1
        let down: CGFloat = pet.midY <= card.midY ? 1 : -1
        let gapX = across > 0 ? pet.minX - card.maxX : card.minX - pet.maxX
        let gapY = down > 0 ? card.minY - pet.maxY : pet.minY - card.maxY
        // If both edges have room, prefer the edge that the center-to-center ray hits.
        let horizontal = gapX >= reach && (gapY < reach
            || abs(pet.midX - card.midX) * card.height >= abs(pet.midY - card.midY) * card.width)
        let dx = horizontal ? across : 0
        let dy = !horizontal && gapY >= reach ? down : 0
        var panel = card
        if dx != 0 { panel.size.width += reach }
        if dx < 0 { panel.origin.x -= reach }
        if dy != 0 { panel.size.height += reach }
        if dy > 0 { panel.origin.y -= reach }

        // Screen space has an upward y axis; this view's origin is at the top left.
        cardFrame = NSRect(x: card.minX - panel.minX, y: panel.maxY - card.maxY,
                           width: card.width, height: card.height - stackHeight)
        cardCenter = NSPoint(x: card.midX - panel.minX, y: panel.maxY - card.midY)
        needsLayout = true
        needsDisplay = true
        guard !cardFrame.isEmpty, dx != 0 || dy != 0 else { pointer = nil; return panel }
        let target = NSPoint(x: pet.midX - panel.minX, y: panel.maxY - pet.midY)
        let inset = min(32, (horizontal ? cardFrame.height : cardFrame.width) / 2)
        let x = dx != 0 ? cardFrame.midX + dx * cardFrame.width / 2
             : min(max(target.x, cardFrame.minX + inset), cardFrame.maxX - inset)
        let y = dy != 0 ? cardFrame.midY + dy * cardFrame.height / 2
             : min(max(target.y, cardFrame.minY + inset), cardFrame.maxY - inset)
        func point(_ length: CGFloat, _ offset: CGFloat) -> NSPoint {
            NSPoint(x: x + dx * length - dy * offset, y: y + dy * length + dx * offset)
        }
        let tip = reach - 1 + (dy > 0 ? stackHeight : 0)
        let halfBase = min(12, inset / 2)
        let along = (target.y - y) * dx - (target.x - x) * dy
        let outward = (target.x - x) * dx + (target.y - y) * dy
        let lean = min(max(tip * along / outward, -halfBase * 2 / 3), halfBase * 2 / 3)
        let tail = NSBezierPath()
        tail.move(to: point(-1, -halfBase))
        tail.curve(to: point(tip, lean), controlPoint1: point(0, -halfBase / 2),
                   controlPoint2: point(tip, lean - halfBase / 4))
        tail.curve(to: point(-1, halfBase), controlPoint1: point(tip, lean + halfBase / 4),
                   controlPoint2: point(0, halfBase / 2))
        pointer = tail
        return panel
    }

    override var headerFrame: NSRect {
        guard message != nil else { return .zero }
        return NSRect(x: cardFrame.minX, y: cardFrame.minY, width: cardFrame.width,
                      height: min(cardFrame.height, cardSize.separatorY + 1))
    }

    override var headerCloseButton: NSView? { close }
    override var solidCenter: NSPoint { cardCenter }
    override func clickHeader() { openSession() }

    override func layout() {
        super.layout()
        guard !cardFrame.isEmpty else { return }
        let size = cardSize
        let inset = cardFrame.minX + size.inset
        let width = max(1, cardFrame.width - 2 * size.inset)
        let height = max(1, cardFrame.height - size.bubbleChromeHeight)
        let top = cardFrame.minY
        icon.frame = NSRect(x: inset, y: top + size.headerTop, width: size.bubbleIconSize, height: size.bubbleIconSize)
        let linked = message?.session != nil
        close.isHidden = !linked
        close.frame = NSRect(x: inset + width - size.closeSize, y: top + size.headerTop + 1,
                             width: size.closeSize, height: size.closeSize)
        window?.invalidateCursorRects(for: self)
        let timeWidth = ceil(timestamp.intrinsicContentSize.width)
        let timeX = linked ? close.frame.minX - (size.headerGap - 2) - timeWidth : inset + width - timeWidth
        let textX = icon.frame.maxX + size.headerGap
        let textY = icon.frame.midY - 15
        timestamp.frame = NSRect(x: timeX, y: textY + 1, width: timeWidth, height: 16)
        source.frame = NSRect(x: textX, y: textY, width: max(1, timeX - textX - (size.headerGap - 2)), height: 18)
        status.frame = NSRect(x: textX, y: source.frame.maxY, width: max(1, inset + width - textX), height: 15)

        let bodyRect = NSRect(x: inset, y: top + size.bubbleBodyTop, width: width, height: height)
        let showReader = expanded && canExpand
        preview.isHidden = showReader
        scroll.isHidden = !showReader
        if showReader {
            let clip = scroll.contentView
            let oldOrigin = clip.bounds.origin
            let needsScroller = textHeight(at: width) > height
            scroll.hasVerticalScroller = needsScroller
            scroll.frame = bodyRect
            let textWidth = max(1, width - (needsScroller ? 14 : 0))
            readingText.setFrameSize(NSSize(width: textWidth, height: max(height, textHeight(at: textWidth))))
            let origin = resetScroll ? .zero : clip.constrainBoundsRect(NSRect(origin: oldOrigin, size: clip.bounds.size)).origin
            if resetScroll || origin != clip.bounds.origin {
                clip.scroll(to: origin)
                scroll.reflectScrolledClipView(clip)
            }
            resetScroll = false
        } else {
            preview.frame = bodyRect
        }

        // Cover the collapsed card below the draggable header and actual controls. In the long reader
        // keep the target inside the document so the scroller and wheel still work.
        if let session = message?.session {
            let opening = openingKeys.contains(session.key)
            let appOnly = session.source == .antigravity
            let title = appOnly ? AntigravityOpenAction.title : "打开会话 ↗"
            jump.setLabel(opening ? "正在打开…" : title)
            let label = appOnly
                ? (opening ? "正在打开 Antigravity 桌面应用" : AntigravityOpenAction.label)
                : "\(opening ? "正在打开" : "打开会话")：\(session.contextLabel)"
            let help = appOnly ? AntigravityOpenAction.help : nil
            jump.toolTip = help ?? label
            jump.setAccessibilityLabel(label)
            jump.setAccessibilityHelp(help)
            bodyLink.setLabel(appOnly ? AntigravityOpenAction.label : "打开会话")
            bodyLink.toolTip = help
            let host: NSView = showReader ? readingText : self
            if bodyLink.superview !== host {
                bodyLink.removeFromSuperview()
                if showReader { host.addSubview(bodyLink) }
                else { addSubview(bodyLink, positioned: .below, relativeTo: scroll) }
            }
            let inner = cardFrame.insetBy(dx: 3, dy: 3)
            let linkTop = max(inner.minY, headerFrame.maxY)
            bodyLink.frame = showReader ? host.bounds : NSRect(x: inner.minX, y: linkTop, width: inner.width,
                                                               height: max(0, inner.maxY - linkTop))
        } else {
            bodyLink.removeFromSuperview()
        }

        let footer = bodyRect.maxY + size.footerGap
        let nav = total > 1
        previous.isHidden = !nav
        next.isHidden = !nav
        let arrowWidth = width < 240 ? 20 : size.arrowWidth
        let expandWidth = width < 240 ? 36 : size.expandWidth
        previous.frame = NSRect(x: inset, y: footer, width: arrowWidth, height: size.footerHeight)
        count.isHidden = !nav
        let actionWidth = size.actionWidth(linked: linked)
        let free = width - actionWidth - (canExpand ? expandWidth + 6 : 0) - arrowWidth * 2 - 8
        let countWidth = min(max(39, ceil(count.intrinsicContentSize.width)), free)
        count.frame = NSRect(x: previous.frame.maxX + 2, y: footer + floor((size.footerHeight - 14) / 2),
                             width: max(1, countWidth), height: 14)
        next.frame = NSRect(x: count.frame.maxX + 2, y: footer, width: arrowWidth, height: size.footerHeight)
        done.isHidden = linked
        jump.isHidden = !linked
        let actionFrame = NSRect(x: inset + width - actionWidth, y: footer, width: actionWidth, height: size.footerHeight)
        (linked ? jump : done).frame = actionFrame
        expand.frame = NSRect(x: actionFrame.minX - expandWidth - 6, y: footer, width: expandWidth, height: size.footerHeight)
        expand.isHidden = !canExpand
        expand.setLabel(expanded ? "收起" : "展开")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        guard !cardFrame.isEmpty else { return }
        let front = cardFrame
        if stackDepth > 0 {
            for depth in (1...stackDepth).reversed() {
                let offset = CGFloat(depth)
                let back = front.insetBy(dx: offset * 6, dy: 0).offsetBy(dx: 0, dy: offset * 4)
                BubblePalette.drawCard(back, fill: BubblePalette.stack)
            }
        }
        BubblePalette.drawCard(front)
        BubblePalette.paper.setFill()
        pointer?.fill()
        BubblePalette.rim.setStroke()
        pointer?.stroke()
        status.textColor?.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: icon.frame, xRadius: 9, yRadius: 9).fill()
        drawDragHandle()
        BubblePalette.rule.setFill()
        NSRect(x: front.minX + cardSize.inset, y: front.minY + cardSize.separatorY,
               width: max(0, front.width - 2 * cardSize.inset), height: 1).fill()
    }

    @objc private func moveBack() { navigate?(-1) }
    @objc private func nextMessage() { navigate?(1) }
    @objc private func dismissCurrent() { dismiss?() }
    @objc private func openSession() {
        guard let session = message?.session else { return }
        open?(session)
    }
    @objc private func toggleExpanded() {
        expanded.toggle()
        resetScroll = true
        needsLayout = true
        resized?()
    }
}

enum BubblePalette {
    static let paper = adaptive(0xFAFDFF, 0x152235)
    static let stack = adaptive(0xE1EEFA, 0x243752)
    static let rim = adaptive(0xAAC5DF, 0x4A6787)
    static let rule = adaptive(0xD6E6F5, 0x304966)
    static let ink = adaptive(0x173454, 0xE5F2FF)
    static let mutedInk = adaptive(0x415A74, 0xB5CBE2)
    static let blueInk = adaptive(0x18548A, 0xCAE7FF)
    static let button = adaptive(0xEDF5FC, 0x203553)
    static let primaryButton = adaptive(0xD9EDFF, 0x274768)
    static let waitingInk = adaptive(0x874A0B, 0xF5BD73)
    static let questionInk = adaptive(0x785C03, 0xFADF7C)
    static let errorInk = adaptive(0xA62C3E, 0xFFA5AE)
    static let doneInk = adaptive(0x27604B, 0x98D9B3)

    static func drawCard(_ rect: NSRect, fill: NSColor = paper) {
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 18, yRadius: 18)
        fill.setFill()
        path.fill()
        rim.setStroke()
        path.stroke()
    }

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> NSColor {
        func color(_ rgb: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                    green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        let lightColor = color(light)
        let darkColor = color(dark)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
        }
    }
}

final class CardScrollView: NSScrollView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class CardButton: NSButton {
    private let prominent: Bool
    private var hover = false

    init(symbol: String? = nil, label: String, prominent: Bool = false) {
        self.prominent = prominent
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            imagePosition = .imageOnly
            contentTintColor = BubblePalette.mutedInk
            toolTip = label
        } else {
            setLabel(label)
        }
        setAccessibilityLabel(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setLabel(_ text: String) {
        if attributedTitle.string != text {
            attributedTitle = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: prominent ? .semibold : .medium),
                .foregroundColor: prominent ? BubblePalette.blueInk : BubblePalette.mutedInk
            ])
            setAccessibilityLabel(text)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard !isTransparent else { return }
        let path = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        (prominent ? BubblePalette.primaryButton : BubblePalette.button).setFill()
        path.fill()
        if hover || isHighlighted {
            BubblePalette.blueInk.withAlphaComponent(isHighlighted ? 0.15 : 0.08).setFill()
            path.fill()
        }
        super.draw(dirtyRect)
    }
}

private extension MessageKind {
    var badge: (title: String, symbol: String, color: NSColor) {
        switch self {
        case .info: return ("提醒", "info.circle", BubblePalette.blueInk)
        case .done: return ("已完成", "checkmark", BubblePalette.doneInk)
        case .waiting: return ("等待处理", "clock", BubblePalette.waitingInk)
        case .error: return ("发生错误", "exclamationmark", BubblePalette.errorInk)
        }
    }
}
