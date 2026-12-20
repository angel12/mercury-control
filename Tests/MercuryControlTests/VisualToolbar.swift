import AppKit
import MercuryCore
import Testing
@testable import MercuryControl

/// Exercise grounding without looking at the user's desktop or issuing input.
@MainActor
enum VisualToolbar {
    static func fixture() throws -> (frame: VisualFrame, expected: CGRect) {
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 960, pixelsHigh: 540,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        CGRect(x: 0, y: 0, width: 960, height: 540).fill()
        NSColor(white: 0.92, alpha: 1).setFill()
        CGRect(x: 0, y: 444, width: 960, height: 96).fill()
        for (index, name) in ["house", "magnifyingglass", "folder", "gearshape", "plus"].enumerated() {
            let icon = try #require(NSImage(systemSymbolName: name, accessibilityDescription: nil))
            let rect = CGRect(x: 72 + index * 192, y: 468, width: 48, height: 48)
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        }
        context.flushGraphics()
        let png = try #require(image.representation(using: .png, properties: [:]))
        let frame = VisualFrame(bounds: CGRect(x: -600, y: 120, width: 480, height: 270),
                                width: 960, height: 540, png: png)
        return (frame, CGRect(x: -276, y: 132, width: 24, height: 24))
    }
}
