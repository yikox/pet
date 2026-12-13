import Foundation

enum CardPosition: String, CaseIterable {
    case automatic, above, below, left, right, custom

    var title: String {
        switch self {
        case .automatic: "自动"
        case .above: "上方"
        case .below: "下方"
        case .left: "左侧"
        case .right: "右侧"
        case .custom: "自定义"
        }
    }
}

// Switching between the list and a reminder should not reset the automatic side.
// Edge avoidance changes the displayed frame, never the user's preference.
struct CardPlacement {
    private var lastSide: CardPosition?

    mutating func frame(near pet: NSRect, in bounds: NSRect, size: CardSize,
                        position: CardPosition, target: NSPoint?,
                        measure: (NSSize) -> NSSize) -> NSRect {
        let gap = pet.insetBy(dx: -12, dy: -12)
        let left = bounds.divided(atDistance: max(0, gap.minX - bounds.minX), from: .minXEdge).slice
        let right = bounds.divided(atDistance: max(0, bounds.maxX - gap.maxX), from: .maxXEdge).slice
        let above = bounds.divided(atDistance: max(0, bounds.maxY - gap.maxY), from: .maxYEdge).slice
        let below = bounds.divided(atDistance: max(0, gap.minY - bounds.minY), from: .minYEdge).slice
        let center = NSPoint(x: pet.midX, y: pet.midY)
        let natural = measure(bounds.size)
        let minimum = min(size.minimumHeight, natural.height)

        func place(_ card: NSSize, in area: NSRect, at point: NSPoint) -> NSRect {
            let x = min(max(point.x - card.width / 2, area.minX), area.maxX - card.width)
            let y = min(max(point.y - card.height / 2, area.minY), area.maxY - card.height)
            return NSRect(origin: NSPoint(x: x, y: y), size: card)
        }

        if position != .automatic {
            let point = position == .custom ? target ?? center : center
            let areas: [(CardPosition, NSRect)] = [(.above, above), (.below, below), (.left, left), (.right, right)]
            // Let a tall list scroll on the chosen side rather than jumping to another side.
            // Only remeasure the winning region: this also configures the long-text reader.
            var closest: NSRect?
            var distance = CGFloat.infinity
            for (side, area) in areas where position == .custom || position == side {
                guard area.width >= natural.width, area.height >= minimum else { continue }
                let limited = NSSize(width: natural.width, height: min(natural.height, area.height))
                let candidate = place(limited, in: area, at: point)
                let delta = hypot(candidate.midX - point.x, candidate.midY - point.y)
                if delta < distance { closest = area; distance = delta }
            }
            if let area = closest {
                let card = area.height < natural.height ? measure(area.size) : natural
                return place(card, in: area, at: point)
            }
        }

        // Stick to the current horizontal side while it fits, as the pet moves.
        if max(left.width, right.width) >= natural.width {
            if lastSide == .left && left.width >= natural.width { return place(natural, in: left, at: center) }
            if lastSide == .right && right.width >= natural.width { return place(natural, in: right, at: center) }
            lastSide = right.width >= left.width ? .right : .left
            return place(natural, in: lastSide == .right ? right : left, at: center)
        }

        lastSide = nil
        let vertical = above.height >= below.height ? above : below
        if vertical.height >= minimum {
            return place(measure(vertical.size), in: vertical, at: center)
        }
        // On tiny displays use the wider side, keeping controls reachable even
        // if there isn't room to separate the two windows completely.
        lastSide = right.width >= left.width ? .right : .left
        let area = lastSide == .right ? right : left
        let width = min(natural.width, max(CardSize.minimumWidth, area.width))
        let compact = measure(NSSize(width: width, height: bounds.height))
        let edge = NSPoint(x: lastSide == .right ? bounds.maxX : bounds.minX, y: center.y)
        return place(compact, in: bounds, at: edge)
    }
}
