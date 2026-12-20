import Foundation

/// The CRC-32 (IEEE 802.3, as ZIP uses it), computed incrementally without zlib.
///
/// ```swift
/// var crc = CRC32()
/// crc.update(Data("hello".utf8))
/// crc.value  // 0x3610A686
/// ```
public struct CRC32: Sendable, Hashable {
    /// The checksum of all bytes so far.
    public private(set) var value: UInt32 = 0

    /// Starts an empty checksum.
    public init() {}

    /// The checksum of `data`.
    public static func checksum(_ data: Data) -> UInt32 {
        var crc = CRC32()
        crc.update(data)
        return crc.value
    }

    /// Adds `data` to the checksum.
    public mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    /// Adds `bytes` to the checksum.
    public mutating func update(_ bytes: UnsafeRawBufferPointer) {
        var crc = ~value
        var index = 0
        let count = bytes.count
        // Slicing-by-8: eight table lookups per eight input bytes.
        Self.tables.withUnsafeBufferPointer { table in
            while count - index >= 8 {
                let one = crc ^ word(bytes, index)
                let two = word(bytes, index + 4)
                var next = table[7 * 256 + Int(one & 0xFF)]
                next ^= table[6 * 256 + Int(one >> 8 & 0xFF)]
                next ^= table[5 * 256 + Int(one >> 16 & 0xFF)]
                next ^= table[4 * 256 + Int(one >> 24)]
                next ^= table[3 * 256 + Int(two & 0xFF)]
                next ^= table[2 * 256 + Int(two >> 8 & 0xFF)]
                next ^= table[1 * 256 + Int(two >> 16 & 0xFF)]
                next ^= table[Int(two >> 24)]
                crc = next
                index += 8
            }
            while index < count {
                crc = (crc >> 8) ^ table[Int((crc ^ UInt32(bytes[index])) & 0xFF)]
                index += 1
            }
        }
        value = ~crc
    }

    private func word(_ bytes: UnsafeRawBufferPointer, _ index: Int) -> UInt32 {
        var value = UInt32(bytes[index])
        value |= UInt32(bytes[index + 1]) << 8
        value |= UInt32(bytes[index + 2]) << 16
        value |= UInt32(bytes[index + 3]) << 24
        return value
    }

    private static let tables: [UInt32] = {
        var tables = [UInt32](repeating: 0, count: 8 * 256)
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 { value = (value >> 1) ^ ((value & 1) == 1 ? 0xEDB8_8320 : 0) }
            tables[index] = value
        }
        for slice in 1..<8 {
            for index in 0..<256 {
                let previous = tables[(slice - 1) * 256 + index]
                tables[slice * 256 + index] = (previous >> 8) ^ tables[Int(previous & 0xFF)]
            }
        }
        return tables
    }()
}
