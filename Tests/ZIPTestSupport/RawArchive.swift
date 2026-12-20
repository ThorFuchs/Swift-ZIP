import Foundation
import ZIPFormat

/// Builds ZIP archives field by field, so tests can produce every kind of
/// damage and unsupported feature that real tools write.
public struct RawEntry: Sendable {
    public var name: [UInt8]
    /// The bytes as stored after the local header.
    public var payload: Data
    /// The unpacked contents, for the CRC-32 and size; defaults to the payload.
    public var contents: Data?
    public var method: UInt16 = 0
    public var flags: UInt16 = 0x0800
    public var versionNeeded: UInt16 = 20
    public var madeBy: UInt16 = 20
    public var external: UInt32 = 0
    public var diskStart: UInt16 = 0
    public var localExtra = Data()
    public var centralExtra = Data()
    public var localName: [UInt8]?
    public var localFlags: UInt16?
    public var localMethod: UInt16?
    /// Overrides of CRC-32, compressed and unpacked size in both headers.
    public var crc: UInt32?
    public var compressedSize: UInt32?
    public var size: UInt32?
    /// Overrides in the local header only.
    public var localCRC: UInt32?
    public var localSize: UInt32?
    public var descriptor: Descriptor?

    public enum Descriptor: Sendable {
        case signed
        case unsigned
        /// A signed descriptor whose CRC-32 is off by one.
        case wrong
    }

    public init(_ name: String, _ payload: Data, contents: Data? = nil, method: UInt16 = 0) {
        self.name = Array(name.utf8)
        self.payload = payload
        self.contents = contents
        self.method = method
    }

    public init(rawName: [UInt8], _ payload: Data) {
        self.name = rawName
        self.payload = payload
    }

    var effectiveCRC: UInt32 { crc ?? CRC32.checksum(contents ?? payload) }
    var effectiveSize: UInt32 { size ?? UInt32((contents ?? payload).count) }
    var effectiveCompressed: UInt32 { compressedSize ?? UInt32(payload.count) }
    var effectiveFlags: UInt16 { flags | (descriptor == nil ? 0 : 0x0008) }

    /// The local header, payload and descriptor.
    public func localRecord() -> Data {
        var out = Data()
        let name = localName ?? self.name
        out.le32(0x0403_4b50)
        out.le16(versionNeeded)
        out.le16(localFlags ?? effectiveFlags)
        out.le16(localMethod ?? method)
        out.le16(0)
        out.le16(0x0021)
        let deferred = descriptor != nil
        out.le32(localCRC ?? (deferred ? 0 : effectiveCRC))
        out.le32(deferred ? 0 : effectiveCompressed)
        out.le32(localSize ?? (deferred ? 0 : effectiveSize))
        out.le16(UInt16(name.count))
        out.le16(UInt16(localExtra.count))
        out.append(contentsOf: name)
        out.append(localExtra)
        out.append(payload)
        switch descriptor {
        case .signed?, .wrong?:
            out.le32(0x0807_4b50)
            out.le32(descriptor == .wrong ? effectiveCRC &+ 1 : effectiveCRC)
            out.le32(effectiveCompressed)
            out.le32(effectiveSize)
        case .unsigned?:
            out.le32(effectiveCRC)
            out.le32(effectiveCompressed)
            out.le32(effectiveSize)
        case nil: break
        }
        return out
    }

    func centralRecord(offset: UInt32) -> Data {
        var out = Data()
        out.le32(0x0201_4b50)
        out.le16(madeBy)
        out.le16(versionNeeded)
        out.le16(effectiveFlags)
        out.le16(method)
        out.le16(0)
        out.le16(0x0021)
        out.le32(effectiveCRC)
        out.le32(effectiveCompressed)
        out.le32(effectiveSize)
        out.le16(UInt16(name.count))
        out.le16(UInt16(centralExtra.count))
        out.le16(0)
        out.le16(diskStart)
        out.le16(0)
        out.le32(external)
        out.le32(offset)
        out.append(contentsOf: name)
        out.append(centralExtra)
        return out
    }
}

public struct RawArchive {
    public var entries: [RawEntry]
    public var prefix = Data()
    public var comment = Data()
    public var disk: UInt16 = 0
    public var entriesOnDisk: UInt16?
    public var entryCount: UInt16?
    public var directorySize: UInt32?
    public var directoryOffset: UInt32?
    public var zip64Locator = false
    /// Local header offsets to use instead of the real ones, by entry index.
    public var localOffsets: [Int: UInt32] = [:]
    /// Bytes between the last entry and the central directory.
    public var gap = Data()

    public init(_ entries: [RawEntry]) { self.entries = entries }

    public func build() -> Data {
        var out = prefix
        var offsets: [UInt32] = []
        for entry in entries {
            offsets.append(UInt32(out.count))
            out.append(entry.localRecord())
        }
        out.append(gap)
        let start = UInt32(out.count)
        var central = Data()
        for (index, entry) in entries.enumerated() {
            central.append(entry.centralRecord(offset: localOffsets[index] ?? offsets[index]))
        }
        out.append(central)
        if zip64Locator {
            out.le32(0x0706_4b50)
            out.append(Data(count: 16))
        }
        out.le32(0x0605_4b50)
        out.le16(disk)
        out.le16(0)
        out.le16(entriesOnDisk ?? entryCount ?? UInt16(entries.count))
        out.le16(entryCount ?? UInt16(entries.count))
        out.le32(directorySize ?? UInt32(central.count))
        out.le32(directoryOffset ?? start)
        out.le16(UInt16(comment.count))
        out.append(comment)
        return out
    }
}

/// Records how an entry arrived.
public struct RecordingSink: ZIPEntrySink, Sendable {
    public var data = Data()
    public var chunks = 0
    public var largestChunk = 0
    public var finished = false
    public var aborted = false
    public var keepsData = true
    public var onWrite: (@Sendable (Int) -> Void)?

    public init(keepsData: Bool = true, onWrite: (@Sendable (Int) -> Void)? = nil) {
        self.keepsData = keepsData
        self.onWrite = onWrite
    }

    public mutating func write(_ bytes: UnsafeRawBufferPointer) throws {
        chunks += 1
        largestChunk = max(largestChunk, bytes.count)
        if keepsData { data.append(contentsOf: bytes) }
        onWrite?(chunks)
    }

    public mutating func finish() throws { finished = true }
    public mutating func abort() { aborted = true }
}

extension Data {
    public mutating func le16(_ value: UInt16) { append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8)]) }
    public mutating func le32(_ value: UInt32) {
        append(contentsOf: [
            UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 24),
        ])
    }
}

/// An extra field with `id` and `payload`.
public func extraField(_ id: UInt16, _ payload: Data) -> Data {
    var out = Data()
    out.le16(id)
    out.le16(UInt16(payload.count))
    out.append(payload)
    return out
}
