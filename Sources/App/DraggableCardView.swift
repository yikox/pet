import AppKit

@MainActor
class DraggableCardView: NSView {
    var move: ((NSPoint, Bool) -> Void)?
    var dragCenter: NSPoint? { headerPress?.target }

    private var headerPress: (pointer: NSPoint, center: NSPoint, target: NSPoint?)?

    override var isFlipped: Bool { true }
    var headerFrame: NSRect { .zero }
    var headerCloseButton: NSView? { nil }
    var solidCenter: NSPoint { NSPoint(x: bounds.midX, y: bounds.midY) }
    func clickHeader() {}

    private var headerRegions: [NSRect] {
        let header = headerFrame
        guard let close = headerCloseButton, !close.isHidden else { return [header] }
        let button = header.intersection(close.frame)
        guard !button.isEmpty else { return [header] }
        return [
            NSRect(x: header.minX, y: header.minY, width: button.minX - header.minX, height: header.height),
            NSRect(x: button.maxX, y: header.minY, width: header.maxX - button.maxX, height: header.height),
            NSRect(x: button.minX, y: header.minY, width: button.width, height: button.minY - header.minY),
            NSRect(x: button.minX, y: button.maxY, width: button.width, height: header.maxY - button.maxY)
        ]
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = super.hitTest(point) else { return nil }
        let local = convert(point, from: superview)
        return headerRegions.contains { $0.contains(local) } ? self : target
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        for region in headerRegions where !region.isEmpty { addCursorRect(region, cursor: .openHand) }
    }

    func drawDragHandle() {
        // Non-key panels may not show cursor rectangles, so keep a visible drag handle as well.
        let header = headerFrame
        guard !header.isEmpty else { return }
        let grip = NSRect(x: header.midX - 9, y: header.minY + 3, width: 18, height: 2)
        BubblePalette.mutedInk.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: grip.intersection(header), xRadius: 1, yRadius: 1).fill()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { cancelMove() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidHide() {
        super.viewDidHide()
        cancelMove()
    }

    func cancelMove() { headerPress = nil }

    override func mouseDown(with event: NSEvent) {
        cancelMove()
        let local = convert(event.locationInWindow, from: nil)
        guard let window, !window.ignoresMouseEvents,
              headerRegions.contains(where: { $0.contains(local) }) else {
            super.mouseDown(with: event)
            return
        }
        // Keep the initial solid center even if the panel moves or resizes during the drag.
        let center = window.convertPoint(toScreen: convert(solidCenter, to: nil))
        headerPress = (window.convertPoint(toScreen: event.locationInWindow), center, nil)
    }

    override func mouseDragged(with event: NSEvent) { trackHeader(event, finished: false) }
    override func mouseUp(with event: NSEvent) { trackHeader(event, finished: true) }

    private func trackHeader(_ event: NSEvent, finished: Bool) {
        guard let press = headerPress, let window, !window.ignoresMouseEvents else { cancelMove(); return }
        if finished { cancelMove() }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let dx = point.x - press.pointer.x, dy = point.y - press.pointer.y
        if press.target == nil {
            let exceedsThreshold = hypot(dx, dy) >= 4
            if finished {
                let local = convert(event.locationInWindow, from: nil)
                if !exceedsThreshold, headerRegions.contains(where: { $0.contains(local) }) { clickHeader() }
                return
            }
            guard exceedsThreshold else { return }
        }
        let target = NSPoint(x: press.center.x + dx, y: press.center.y + dy)
        if !finished { headerPress?.target = target }
        move?(target, finished)
    }
}
