import Foundation

public struct ModelCapacity: Sendable {
    // Default to the full text size when a resident-weight estimate is unavailable.
    public static let qwenBytes: UInt64 = 36_239_364_384
    public enum Recommendation: Equatable, Sendable {
        case unsupported, lowMemory, lowDisk, busy, fits
    }
    public static func recommend(appleSilicon: Bool, physical: UInt64, available: UInt64, disk: UInt64,
                                 textBytesOnDisk: UInt64 = 0, textBytes: UInt64 = qwenBytes,
                                 residentBytes: UInt64? = nil) -> Recommendation {
        guard appleSilicon else { return .unsupported }
        let weights = residentBytes ?? textBytes
        // Decimal GB for runtime overhead, binary GiB to match the installer’s disk check.
        let memoryReserve: UInt64 = 4_000_000_000
        let diskReserve: UInt64 = 4 << 30
        let budget = physical / 4 * 3
        guard budget >= memoryReserve, budget - memoryReserve >= weights else { return .lowMemory }
        guard disk >= diskReserve, disk - diskReserve >= textBytes - min(textBytesOnDisk, textBytes) else { return .lowDisk }
        guard available >= memoryReserve, available - memoryReserve >= weights else { return .busy }
        return .fits
    }
}
