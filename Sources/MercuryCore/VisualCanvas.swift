import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Qwen3.5 mixes pixel and normalized coordinates. Make those conventions
/// coincide without stretching the window. Never accept a point in the bars.
struct VisualCanvas {
    static let side = 1000
    let content: CGRect
    let png: Data

    init(_ frame: VisualFrame) throws {
        guard let source = CGImageSourceCreateWithData(frame.png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == frame.width, image.height == frame.height,
              let canvas = CGContext(data: nil, width: Self.side, height: Self.side, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw VisualFailure.capture }
        let side = CGFloat(Self.side)
        let scale = side / CGFloat(max(image.width, image.height))
        let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
        content = CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h)
        canvas.setFillColor(CGColor(gray: 0.5, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: side, height: side))
        canvas.draw(image, in: content)
        let data = NSMutableData()
        guard let rendered = canvas.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw VisualFailure.capture }
        CGImageDestinationAddImage(dest, rendered, nil)
        guard CGImageDestinationFinalize(dest) else { throw VisualFailure.capture }
        png = data as Data
    }

    func point(x: Int, y: Int, in frame: VisualFrame) throws -> CGPoint {
        let center = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)
        guard content.contains(center) else { throw VisualFailure.invalid }
        let px = (center.x - content.minX) * CGFloat(frame.width) / content.width
        let py = (center.y - content.minY) * CGFloat(frame.height) / content.height
        return try frame.point(x: Int(px), y: Int(py))
    }

    static let schema = Data(#"{"type":"object","properties":{"matches":{"type":"array","items":{"type":"object","properties":{"x":{"type":"integer"},"y":{"type":"integer"}},"required":["x","y"],"additionalProperties":false}}},"required":["matches"],"additionalProperties":false}"#.utf8)
}
