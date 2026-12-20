import CoreGraphics
import Foundation
import ImageIO
import MercuryCore
import UniformTypeIdentifiers

/// Probe two aspect ratios. A normalized 0–1000 answer cannot pass both
/// by chance merely because one image dimension is close to 1000.
enum VisualCalibration {
    static func check(_ provider: any ModelProvider) async throws {
        for (width, height, x, y) in [(640, 400, 460, 120), (1440, 900, 1090, 670)] {
            guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw VisualFailure.capture }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            canvas.setFillColor(CGColor(gray: 1, alpha: 1))
            canvas.fill(bounds)
            canvas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            canvas.fillEllipse(in: CGRect(x: x - 28, y: height - y - 28, width: 56, height: 56))
            let data = NSMutableData()
            guard let image = canvas.makeImage(),
                  let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { throw VisualFailure.capture }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { throw VisualFailure.capture }
            let frame = VisualFrame(bounds: bounds, width: width, height: height, png: data as Data)
            let result = try await VisualTarget.propose("click the red circle", provider: provider, consent: true,
                                                        capture: { frame }, current: { true })
            guard hypot(result.point.x - CGFloat(x), result.point.y - CGFloat(y)) <= 24 else {
                throw VisualFailure.calibration
            }
        }
    }
}
