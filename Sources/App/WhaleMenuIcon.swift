import AppKit

enum WhaleMenuIcon {
    static func makeImage(accessibilityDescription: String) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / size.width, y: rect.height / size.height)
            NSColor.black.setFill()
            silhouette().fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func silhouette() -> NSBezierPath {
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }
        let path = NSBezierPath()

        // Follow the back into the two raised flukes, then round the belly and head.
        path.move(to: point(7.2, 12.1))
        path.curve(to: point(13.4, 7.3), controlPoint1: point(10.1, 12.1), controlPoint2: point(12.5, 10.7))
        path.curve(to: point(14.8, 8.2), controlPoint1: point(13.8, 7.6), controlPoint2: point(14.3, 7.9))
        path.curve(to: point(14.5, 11.8), controlPoint1: point(14, 9.3), controlPoint2: point(13.9, 11))
        path.curve(to: point(16.4, 9.6), controlPoint1: point(15.3, 11.6), controlPoint2: point(16.1, 10.6))
        path.curve(to: point(18.8, 11.1), controlPoint1: point(16.9, 10.5), controlPoint2: point(18.1, 11.3))
        path.curve(to: point(19.1, 10.5), controlPoint1: point(19, 11), controlPoint2: point(19.2, 10.8))
        path.curve(to: point(16.6, 7.1), controlPoint1: point(18.9, 8.9), controlPoint2: point(17.9, 7.7))
        path.curve(to: point(14.2, 4.3), controlPoint1: point(16, 5.9), controlPoint2: point(15.1, 5))
        path.curve(to: point(7.4, 2), controlPoint1: point(12.5, 2.5), controlPoint2: point(10.3, 2))
        path.curve(to: point(1, 6.7), controlPoint1: point(3.6, 2), controlPoint2: point(1, 3.9))
        path.curve(to: point(7.2, 12.1), controlPoint1: point(1, 9.7), controlPoint2: point(3.7, 12.1))
        path.close()

        // Even-odd fill leaves the eye transparent in either appearance.
        path.windingRule = .evenOdd
        path.appendOval(in: NSRect(x: 3, y: 5.1, width: 2.4, height: 2.4))

        // Leave space between the three drops so the fan reads at 1×.
        path.move(to: point(6.3, 13.4))
        path.curve(to: point(3.7, 15.2), controlPoint1: point(5, 13.5), controlPoint2: point(3.7, 14.4))
        path.curve(to: point(4.7, 15.9), controlPoint1: point(3.7, 15.7), controlPoint2: point(4.2, 16))
        path.curve(to: point(6.3, 13.4), controlPoint1: point(5.5, 15.8), controlPoint2: point(6, 14.6))
        path.close()

        path.move(to: point(7.8, 13.7))
        path.curve(to: point(6.8, 16.4), controlPoint1: point(7.3, 14.5), controlPoint2: point(6.8, 15.6))
        path.curve(to: point(8.8, 16.4), controlPoint1: point(6.8, 17.8), controlPoint2: point(8.8, 17.8))
        path.curve(to: point(7.8, 13.7), controlPoint1: point(8.8, 15.6), controlPoint2: point(8.3, 14.5))
        path.close()

        path.move(to: point(9.3, 13.4))
        path.curve(to: point(10.9, 15.9), controlPoint1: point(9.6, 14.6), controlPoint2: point(10.1, 15.8))
        path.curve(to: point(11.9, 15.2), controlPoint1: point(11.4, 16), controlPoint2: point(11.9, 15.7))
        path.curve(to: point(9.3, 13.4), controlPoint1: point(11.9, 14.4), controlPoint2: point(10.6, 13.5))
        path.close()
        return path
    }
}
