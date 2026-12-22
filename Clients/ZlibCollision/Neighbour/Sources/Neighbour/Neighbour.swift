import CZlib
import Foundation

/// The CRC-32 of `data`, computed by zlib through this package's own bridge.
public func neighbourChecksum(_ data: Data) -> UInt32 {
    data.withUnsafeBytes { bytes in
        UInt32(crc32(0, bytes.baseAddress?.assumingMemoryBound(to: Bytef.self), uInt(bytes.count)))
    }
}
