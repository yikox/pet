import AppKit

@MainActor
final class PetBubbleView: NSView {
    static let preferredWidth: CGFloat = 344
    static let minimumWidth: CGFloat = 250
    static let minimumHeight: CGFloat = 144
    private static let inset: CGFloat = 15
    private static let bodyTop: CGFloat = 59
    private static let footerGap: CGFloat = 11
    private static let footerHeight: CGFloat = 26
    private static let bottom: CGFloat = 12
    private static let fixedHeight = bodyTop + footerGap + footerHeight + bottom
    private static let font = NSFont.systemFont(ofSize: 13)
    private static let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font)) + 2

    var navigate: ((Int) -> Void)?
    var dismiss: (() -> Void)?
    var open: ((String) -> Void)?
    var resized: (() -> Void)?
    var openingID: String? {
        didSet { if openingID != oldValue { needsLayout = true } }
    }

    private let source = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")
    private let timestamp = NSTextField(labelWithString: "")
    private var cardFrame = NSRect.zero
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

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.preferredWidth, height: Self.minimumHeight))
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pet 提醒")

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
        let natural = textHeight(at: limit.width - Self.inset * 2 - 4)
        let available = max(Self.lineHeight, limit.height - Self.fixedHeight - stackHeight)
        let collapsed = min(natural, available, 3 * Self.lineHeight + 2)
        canExpand = natural > collapsed
        // With no extra vertical space, expansion still exposes a scrollable reader.
        let height = expanded ? min(natural, available, 245) : collapsed
        return NSSize(width: limit.width, height: Self.fixedHeight + height + stackHeight)
    }

    // Only the little speech tail extends into the gap between the two windows.
    func panelFrame(for card: NSRect, pointingAt pet: NSRect) -> NSRect {
        let reach: CGFloat = 10
        var panel = card
        var dx: CGFloat = 0, dy: CGFloat = 0
        if pet.minX >= card.maxX + reach { dx = 1; panel.size.width += reach }
        else if pet.maxX <= card.minX - reach { dx = -1; panel.origin.x -= reach; panel.size.width += reach }
        else if pet.minY >= card.maxY + reach { dy = -1; panel.size.height += reach }
        else if pet.maxY <= card.minY - reach { dy = 1; panel.origin.y -= reach; panel.size.height += reach }

        // Screen space has an upward y axis; this view's origin is at the top left.
        cardFrame = NSRect(x: card.minX - panel.minX, y: panel.maxY - card.maxY,
                           width: card.width, height: card.height - stackHeight)
        needsLayout = true
        needsDisplay = true
        guard dx != 0 || dy != 0 else { pointer = nil; return panel }
        let x = dx != 0 ? cardFrame.midX + dx * cardFrame.width / 2
            : min(max(pet.midX - panel.minX, cardFrame.minX + 32), cardFrame.maxX - 32)
        let y = dy != 0 ? cardFrame.midY + dy * cardFrame.height / 2
            : min(max(panel.maxY - pet.midY, cardFrame.minY + 32), cardFrame.maxY - 32)
        func point(_ length: CGFloat, _ offset: CGFloat) -> NSPoint {
            NSPoint(x: x + dx * length - dy * offset, y: y + dy * length + dx * offset)
        }
        let tip = reach - 1 + (dy > 0 ? stackHeight : 0)
        let tail = NSBezierPath()
        tail.move(to: point(-1, -12))
        tail.curve(to: point(tip, 0), controlPoint1: point(0, -6), controlPoint2: point(tip, -3))
        tail.curve(to: point(-1, 12), controlPoint1: point(tip, 3), controlPoint2: point(0, 6))
        pointer = tail
        return panel
    }

    override func layout() {
        super.layout()
        guard !cardFrame.isEmpty else { return }
        let inset = cardFrame.minX + Self.inset
        let width = cardFrame.width - 2 * Self.inset
        let height = max(1, cardFrame.height - Self.fixedHeight)
        let top = cardFrame.minY
        icon.frame = NSRect(x: inset, y: top + 12, width: 28, height: 28)
        let linked = message?.session != nil
        close.isHidden = !linked
        close.frame = NSRect(x: inset + width - 24, y: top + 13, width: 24, height: 24)
        let timeWidth = ceil(timestamp.intrinsicContentSize.width)
        let timeX = inset + width - timeWidth - (linked ? 32 : 0)
        timestamp.frame = NSRect(x: timeX, y: top + 12, width: timeWidth, height: 16)
        source.frame = NSRect(x: inset + 38, y: top + 11, width: max(1, timeX - inset - 46), height: 18)
        status.frame = NSRect(x: inset + 38, y: top + 29, width: width - 38, height: 15)

        let bodyRect = NSRect(x: inset, y: top + Self.bodyTop, width: width, height: height)
        let showReader = expanded && canExpand
        preview.isHidden = showReader
        scroll.isHidden = !showReader
        if showReader {
            let needsScroller = textHeight(at: width) > height
            scroll.hasVerticalScroller = needsScroller
            scroll.frame = bodyRect
            let textWidth = max(1, width - (needsScroller ? 14 : 0))
            readingText.setFrameSize(NSSize(width: textWidth, height: max(height, textHeight(at: textWidth))))
            if resetScroll {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                resetScroll = false
            }
        } else {
            preview.frame = bodyRect
        }

        // Cover the collapsed card, below the actual controls. In the long reader
        // keep the target inside the document so the scroller and wheel still work.
        if linked {
            jump.setLabel(openingID == message?.session?.id ? "正在打开…" : "打开会话 ↗")
            let host: NSView = showReader ? readingText : self
            if bodyLink.superview !== host {
                bodyLink.removeFromSuperview()
                if showReader { host.addSubview(bodyLink) }
                else { addSubview(bodyLink, positioned: .below, relativeTo: scroll) }
            }
            bodyLink.frame = showReader ? host.bounds : cardFrame.insetBy(dx: 3, dy: 3)
        } else {
            bodyLink.removeFromSuperview()
        }

        let footer = bodyRect.maxY + Self.footerGap
        let nav = total > 1
        previous.isHidden = !nav
        next.isHidden = !nav
        let arrowWidth: CGFloat = width < 240 ? 20 : 25
        let expandWidth: CGFloat = width < 240 ? 36 : 48
        previous.frame = NSRect(x: inset, y: footer, width: arrowWidth, height: Self.footerHeight)
        count.isHidden = !nav
        let actionWidth: CGFloat = linked ? 74 : 64
        let free = width - actionWidth - (canExpand ? expandWidth + 6 : 0) - arrowWidth * 2 - 8
        let countWidth = min(max(39, ceil(count.intrinsicContentSize.width)), free)
        count.frame = NSRect(x: previous.frame.maxX + 2, y: footer + 6, width: max(1, countWidth), height: 14)
        next.frame = NSRect(x: count.frame.maxX + 2, y: footer, width: arrowWidth, height: Self.footerHeight)
        done.isHidden = linked
        jump.isHidden = !linked
        let actionFrame = NSRect(x: inset + width - actionWidth, y: footer, width: actionWidth, height: Self.footerHeight)
        (linked ? jump : done).frame = actionFrame
        expand.frame = NSRect(x: actionFrame.minX - expandWidth - 6, y: footer, width: expandWidth, height: Self.footerHeight)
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
        BubblePalette.rule.setFill()
        NSRect(x: front.minX + Self.inset, y: front.minY + 49, width: front.width - 2 * Self.inset, height: 1).fill()
    }

    @objc private func moveBack() { navigate?(-1) }
    @objc private func nextMessage() { navigate?(1) }
    @objc private func dismissCurrent() { dismiss?() }
    @objc private func openSession() {
        guard let session = message?.session else { return }
        open?(session.id)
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
