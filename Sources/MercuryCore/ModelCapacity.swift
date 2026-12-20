import Foundation

public struct ModelCapacity: Sendable {
    // Text weights only. Use the entire download as a conservative memory estimate
    // until a measured runtime profile is available.
    public static let qwenBytes: UInt64 = 36_239_364_384
    public enum Recommendation: Equatable, Sendable {
        case unsupported, lowMemory, lowDisk, busy, qwen4
    }
    public static func recommend(appleSilicon: Bool, physical: UInt64, available: UInt64, disk: UInt64,
                                 textBytesOnDisk: UInt64 = 0) -> Recommendation {
        guard appleSilicon else { return .unsupported }
        let reserve: UInt64 = 4 * 1_073_741_824
        guard physical / 4 * 3 >= qwenBytes + reserve else { return .lowMemory }
        guard disk >= qwenBytes - min(textBytesOnDisk, qwenBytes) + reserve else { return .lowDisk }
        guard available >= qwenBytes + reserve else { return .busy }
        return .qwen4
    }
}
