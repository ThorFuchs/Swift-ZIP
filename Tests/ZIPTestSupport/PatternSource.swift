import Foundation
import ZIPFormat

/// A source of any size that repeats one 64 KiB block of fixed pseudo-random
/// bytes, so tests can stream gigabytes without holding them.
public struct PatternSource: ZIPByteSource {
    public let count: UInt64
    private let block: Data
    /// Reports at most this many bytes, to act like a file that shrank.
    private let available: UInt64

    public init(count: UInt64, seed: UInt64 = 1, available: UInt64? = nil) {
        self.count = count
        self.available = min(available ?? count, count)
        var state = seed
        var block = Data(count: 65_536)
        for index in 0..<block.count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            block[index] = UInt8(truncatingIfNeeded: state >> 56)
        }
        self.block = block
    }

    public func read(at offset: UInt64, length: Int) throws -> Data {
        guard offset < available else { return Data() }
        var result = Data()
        result.reserveCapacity(length)
        var position = offset
        let end = min(offset + UInt64(length), available)
        while position < end {
            let start = Int(position % 65_536)
            let take = min(65_536 - start, Int(end - position))
            result.append(block[start..<(start + take)])
            position += UInt64(take)
        }
        return result
    }

    /// All bytes, for small counts.
    public var bytes: Data { (try? read(at: 0, length: Int(count))) ?? Data() }
}
