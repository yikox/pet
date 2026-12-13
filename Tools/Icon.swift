import AppKit

// Build a macOS icon from the same illustration used by the desktop pet.
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard let portrait = NSImage(contentsOf: source) else { fatalError("Cannot decode \(source.lastPathComponent)") }
for side in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = side * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = graphics
        let factor = CGFloat(pixels) / 256
        graphics.cgContext.scaleBy(x: factor, y: factor)
        let tile = NSBezierPath(roundedRect: NSRect(x: 23, y: 23, width: 210, height: 210),
                                xRadius: 48, yRadius: 48)
        graphics.cgContext.saveGState()
        graphics.cgContext.setShadow(offset: CGSize(width: 0, height: -3 * factor), blur: 6 * factor)
        NSColor.white.setFill()
        tile.fill()
        graphics.cgContext.restoreGState()
        NSGradient(starting: NSColor(srgbRed: 0.92, green: 0.98, blue: 1.0, alpha: 1),
                   ending: NSColor(srgbRed: 0.38, green: 0.66, blue: 0.98, alpha: 1))!
            .draw(in: tile, angle: -75)
        // A head-and-shoulders crop keeps the eyes readable in Finder's small sizes.
        tile.addClip()
        graphics.imageInterpolation = .high
        let width: CGFloat = 202
        let height = width * portrait.size.height / portrait.size.width
        portrait.draw(in: NSRect(x: 32, y: 229 - height, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(side)x\(side)\(scale == 2 ? "@2x" : "").png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
