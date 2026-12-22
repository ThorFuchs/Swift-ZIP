import Foundation

/// How an entry's bytes are stored.
public enum ZIPCompressionMethod: UInt16, Sendable, Hashable {
    /// Uncompressed.
    case stored = 0
    /// Raw Deflate (RFC 1951).
    case deflate = 8
}

/// One file, folder or symbolic link of an archive, as the central directory
/// describes it after every check of ``ZIPReader`` passed.
public struct ZIPEntry: Sendable, Hashable {
    /// What an entry is.
    public enum Kind: Sendable, Hashable {
        case file
        case directory
        /// A Unix symbolic link; its contents are the link target. Readers
        /// that write to disk should skip or refuse it.
        case symbolicLink
    }

    /// The entry's name as stored, decoded.
    public let name: String
    /// The checked relative path: components joined by `/`, no trailing `/`.
    public let path: String
    /// What the entry is.
    public let kind: Kind
    /// How its bytes are stored.
    public let method: ZIPCompressionMethod
    /// The CRC-32 of the unpacked bytes.
    public let crc32: UInt32
    /// Stored bytes.
    public let compressedSize: UInt64
    /// Unpacked bytes.
    public let size: UInt64
    /// The stored modification time.
    public let modified: ZIPDOSDateTime
    /// The writer's host system and ZIP version.
    public let versionMadeBy: UInt16
    /// Host-specific attributes, such as a Unix mode in the upper 16 bits.
    public let externalAttributes: UInt32
    /// The position in the central directory.
    public let index: Int
    /// The offset of the entry's local header.
    public let localHeaderOffset: UInt64
    let dataOffset: UInt64

    /// The Unix mode, when a Unix or macOS tool wrote the entry.
    public var unixMode: UInt16? {
        let host = versionMadeBy >> 8
        guard host == 3 || host == 19, externalAttributes >> 16 != 0 else { return nil }
        return UInt16(externalAttributes >> 16)
    }
}

/// Receives an entry's bytes while ``ZIPReader`` unpacks it.
///
/// Bytes arrive in pieces of at most 64 KiB. They are provisional until
/// ``finish()``: when the size or CRC-32 turns out wrong, or the task is
/// cancelled, the reader calls ``abort()`` instead and throws.
public protocol ZIPEntrySink {
    /// Takes the next piece of the entry.
    mutating func write(_ bytes: UnsafeRawBufferPointer) throws
    /// Called once all bytes arrived and matched their size and CRC-32.
    mutating func finish() throws
    /// Called instead of ``finish()`` when unpacking failed.
    mutating func abort()
}

extension ZIPEntrySink {
    public mutating func finish() throws {}
    public mutating func abort() {}
}

/// Collects an entry in memory.
public struct ZIPDataSink: ZIPEntrySink {
    /// The bytes so far.
    public private(set) var data = Data()
    /// Starts empty.
    public init() {}
    public mutating func write(_ bytes: UnsafeRawBufferPointer) throws { data.append(contentsOf: bytes) }
    public mutating func abort() { data = Data() }
}

/// Reads a ZIP archive after checking all of its structure.
///
/// Opening a reader reads the end record, every central directory record
/// and every local header, and checks them against each other and against
/// the ``ZIPReadProfile``: paths, collisions, sizes, ratios, overlapping
/// entries, data descriptors, and the features the profile refuses. Entry
/// contents are only read by ``extract(_:to:)``, which checks the size and
/// CRC-32 while it streams, so archives far larger than memory can be
/// unpacked entry by entry.
///
/// ```swift
/// let reader = try ZIPReader(ZIPFileSource(url: archiveURL), profile: .storeAndDeflate)
/// for entry in reader.entries where entry.kind == .file {
///     var sink = MyFileSink(entry.path)
///     try reader.extract(entry, to: &sink)
/// }
/// ```
public struct ZIPReader: Sendable {
    /// The entries in central directory order. Folder entries that name the
    /// archive root, such as `./`, are left out.
    public let entries: [ZIPEntry]
    /// The archive comment.
    public let comment: Data
    /// The profile the archive was checked against.
    public let profile: ZIPReadProfile
    private let source: any ZIPByteSource

    /// Checks the archive in `data`.
    public init(data: Data, profile: ZIPReadProfile = .stored) throws {
        try self.init(ZIPDataSource(data), profile: profile)
    }

    /// Checks the archive in `source`.
    public init(_ source: any ZIPByteSource, profile: ZIPReadProfile = .stored) throws {
        self.source = source
        self.profile = profile
        let reader = BoundedReader(source: source, size: source.count)
        let end = try EndRecord.locate(reader, profile: profile)
        comment = end.comment
        var records = try CentralRecord.parseAll(end, reader: reader, profile: profile)
        try records.checkLocalHeaders(reader: reader, directoryOffset: end.directoryOffset, profile: profile)
        entries = records.compactMap(\.entry)
    }

    /// Unpacks `entry` into `sink`, checking its size and CRC-32.
    ///
    /// - Throws: ``ZIPError`` when the bytes don't match the directory, an
    ///   error from the sink, or `CancellationError` when the task is
    ///   cancelled. The sink's ``ZIPEntrySink/abort()`` runs first.
    public func extract<Sink: ZIPEntrySink>(_ entry: ZIPEntry, to sink: inout Sink) throws {
        guard entries.indices.contains(entry.index), entries[entry.index] == entry else {
            throw ZIPError(.invalidEntry, "entry is not from this archive", path: entry.name)
        }
        do {
            try unpack(entry, into: &sink)
            try sink.finish()
        } catch {
            sink.abort()
            throw error
        }
    }

    /// The unpacked bytes of `entry`.
    public func data(for entry: ZIPEntry) throws -> Data {
        var sink = ZIPDataSink()
        try extract(entry, to: &sink)
        return sink.data
    }

    private func unpack<Sink: ZIPEntrySink>(_ entry: ZIPEntry, into sink: inout Sink) throws {
        let reader = BoundedReader(source: source, size: source.count)
        var crc = CRC32()
        var produced: UInt64 = 0
        var position = entry.dataOffset
        let end = entry.dataOffset + entry.compressedSize
        let decompressor: (any ZIPDecompressor)?
        switch entry.method {
        case .stored: decompressor = nil
        case .deflate:
            guard let inflater = profile.inflater else {
                throw ZIPError.unsupported("Deflate is not enabled in this profile", path: entry.name)
            }
            decompressor = try inflater()
        }
        var finished = decompressor == nil
        func deliver(_ bytes: UnsafeRawBufferPointer) throws {
            // Small inputs can inflate to many pieces, so check here too.
            try Task.checkCancellation()
            produced += UInt64(bytes.count)
            guard produced <= entry.size else {
                throw ZIPError.corrupt("entry unpacks to more bytes than declared", path: entry.name)
            }
            crc.update(bytes)
            try sink.write(bytes)
        }
        while position < end {
            try Task.checkCancellation()
            let chunk = try reader.read(position, Int(min(65_536, end - position)), "entry data")
            if let decompressor {
                guard !finished else {
                    throw ZIPError.corrupt("data after the end of the Deflate stream", path: entry.name)
                }
                let result = try chunk.withUnsafeBytes { try decompressor.decompress($0, output: deliver) }
                finished = result.finished
                if result.consumed < chunk.count {
                    throw ZIPError.corrupt(
                        finished ? "data after the end of the Deflate stream" : "Deflate stream made no progress",
                        path: entry.name)
                }
            } else {
                try chunk.withUnsafeBytes(deliver)
            }
            position += UInt64(chunk.count)
        }
        if let decompressor, !finished {
            // An empty stream still needs its end-of-block marker.
            let result = try decompressor.decompress(UnsafeRawBufferPointer(start: nil, count: 0), output: deliver)
            guard result.finished else {
                throw ZIPError.corrupt("Deflate stream is truncated", path: entry.name)
            }
        }
        guard produced == entry.size else {
            throw ZIPError.corrupt("entry unpacks to fewer bytes than declared", path: entry.name)
        }
        guard crc.value == entry.crc32 else {
            throw ZIPError(.checksumMismatch, "CRC-32 does not match", path: entry.name)
        }
    }
}

// MARK: - Structures

private enum Signature {
    static let local: UInt32 = 0x0403_4b50
    static let central: UInt32 = 0x0201_4b50
    static let end: UInt32 = 0x0605_4b50
    static let zip64End: UInt32 = 0x0606_4b50
    static let zip64Locator: UInt32 = 0x0706_4b50
    static let descriptor: UInt32 = 0x0807_4b50
    static let spannedMarker: UInt32 = 0x3030_4b50
}

private struct EndRecord {
    let offset: UInt64
    let entryCount: Int
    let directoryOffset: UInt64
    /// Where the central directory ends: the ZIP64 end record or the end record.
    let directoryEnd: UInt64
    let comment: Data

    static func locate(_ reader: BoundedReader, profile: ZIPReadProfile) throws -> EndRecord {
        let limits = profile.limits
        guard reader.size >= 22 else { throw ZIPError.corrupt("too short to be a ZIP archive") }
        var head = FieldReader(try reader.read(0, 4, "signature"), at: 0)
        let first = try head.u32()
        if first == Signature.descriptor || first == Signature.spannedMarker {
            throw ZIPError.unsupported("multi-part (spanned) archive", at: 0)
        }
        // The end record is the last 22 bytes plus a comment of up to 65 535.
        let start = reader.size - min(reader.size, 22 + 0xFFFF)
        let tail = try reader.read(start, Int(reader.size - start), "end of central directory")
        let found: Int? = tail.withUnsafeBytes { bytes in
            var index = bytes.count - 22
            while index >= 0 {
                if bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self).littleEndian == Signature.end {
                    let commentLength = Int(
                        bytes.loadUnaligned(fromByteOffset: index + 20, as: UInt16.self).littleEndian)
                    if index + 22 + commentLength == bytes.count { return index }
                }
                index -= 1
            }
            return nil
        }
        guard let found else { throw ZIPError.corrupt("no end of central directory record") }
        let offset = start + UInt64(found)
        var fields = FieldReader(tail.subdata(in: (tail.startIndex + found)..<tail.endIndex), at: offset)
        try fields.skip(4)
        let disk = try fields.u16()
        let directoryDisk = try fields.u16()
        let entriesOnDisk = try fields.u16()
        let entries = try fields.u16()
        let size = try fields.u32()
        let directoryOffset = try fields.u32()
        let commentLength = Int(try fields.u16())
        let comment = try fields.take(commentLength)

        var hasLocator = false
        if offset >= 20 {
            var locator = FieldReader(try reader.read(offset - 20, 4, "ZIP64 locator"), at: offset - 20)
            hasLocator = try locator.u32() == Signature.zip64Locator
        }
        let sentinel =
            entries == 0xFFFF || entriesOnDisk == 0xFFFF || size == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF
        if (hasLocator || sentinel) && !profile.zip64 {
            throw ZIPError.unsupported("ZIP64 archive", at: hasLocator ? offset - 20 : offset)
        }
        if hasLocator {
            return try zip64(
                reader, locatorOffset: offset - 20, endOffset: offset, comment: comment, limits: limits,
                legacy: (disk, directoryDisk, entriesOnDisk, entries, size, directoryOffset))
        }
        if sentinel { throw ZIPError.corrupt("ZIP64 values without a ZIP64 end record", at: offset) }
        guard disk == 0, directoryDisk == 0, entriesOnDisk == entries else {
            throw ZIPError.unsupported("multi-part archive", at: offset)
        }
        guard Int(entries) <= limits.maximumEntries else {
            throw ZIPError.limit("\(entries) entries, at most \(limits.maximumEntries) allowed")
        }
        let directoryEnd = UInt64(directoryOffset) + UInt64(size)
        guard directoryEnd == offset else {
            throw ZIPError.corrupt(
                directoryEnd > offset
                    ? "central directory runs past the end record" : "unexpected bytes before the end record",
                at: UInt64(directoryOffset))
        }
        return EndRecord(
            offset: offset, entryCount: Int(entries), directoryOffset: UInt64(directoryOffset),
            directoryEnd: offset, comment: comment)
    }

    /// The ZIP64 locator and end record, which must sit directly before the
    /// end record and agree with every field it doesn't mark as ZIP64.
    private static func zip64(
        _ reader: BoundedReader, locatorOffset: UInt64, endOffset: UInt64, comment: Data, limits: ZIPLimits,
        legacy: (
            disk: UInt16, directoryDisk: UInt16, entriesOnDisk: UInt16, entries: UInt16, size: UInt32,
            offset: UInt32
        )
    ) throws -> EndRecord {
        var locator = FieldReader(try reader.read(locatorOffset, 20, "ZIP64 locator"), at: locatorOffset)
        try locator.skip(4)
        let recordDisk = try locator.u32()
        let recordOffset = try locator.u64()
        let disks = try locator.u32()
        guard recordDisk == 0, disks <= 1 else { throw ZIPError.unsupported("multi-part archive", at: locatorOffset) }
        guard recordOffset <= locatorOffset, locatorOffset - recordOffset >= 56 else {
            throw ZIPError.corrupt("ZIP64 end record out of range", at: recordOffset)
        }
        var record = FieldReader(try reader.read(recordOffset, 56, "ZIP64 end record"), at: recordOffset)
        guard try record.u32() == Signature.zip64End else {
            throw ZIPError.corrupt("bad ZIP64 end record signature", at: recordOffset)
        }
        let recordSize = try record.u64()
        try record.skip(4)
        let disk = try record.u32()
        let directoryDisk = try record.u32()
        let entriesOnDisk = try record.u64()
        let entries = try record.u64()
        let size = try record.u64()
        let directoryOffset = try record.u64()
        // Extensible data may follow, but the record must end at the locator.
        guard recordSize >= 44, try checkedSum(recordOffset, checkedSum(12, recordSize)) == locatorOffset else {
            throw ZIPError.corrupt("ZIP64 end record size does not reach the locator", at: recordOffset)
        }
        guard disk == 0, directoryDisk == 0, entriesOnDisk == entries,
            legacy.disk == 0 || legacy.disk == 0xFFFF, legacy.directoryDisk == 0 || legacy.directoryDisk == 0xFFFF
        else { throw ZIPError.unsupported("multi-part archive", at: recordOffset) }
        let agrees =
            (legacy.entries == 0xFFFF || UInt64(legacy.entries) == entries)
            && (legacy.entriesOnDisk == 0xFFFF || UInt64(legacy.entriesOnDisk) == entries)
            && (legacy.size == 0xFFFF_FFFF || UInt64(legacy.size) == size)
            && (legacy.offset == 0xFFFF_FFFF || UInt64(legacy.offset) == directoryOffset)
        guard agrees else { throw ZIPError.corrupt("ZIP64 end record contradicts the end record", at: recordOffset) }
        guard entries <= UInt64(limits.maximumEntries) else {
            throw ZIPError.limit("\(entries) entries, at most \(limits.maximumEntries) allowed")
        }
        guard try checkedSum(directoryOffset, size) == recordOffset else {
            throw ZIPError.corrupt("central directory does not end at the ZIP64 end record", at: directoryOffset)
        }
        return EndRecord(
            offset: endOffset, entryCount: Int(entries), directoryOffset: directoryOffset, directoryEnd: recordOffset,
            comment: comment)
    }
}

/// Refuses general-purpose flags and ZIP versions that no method here needs.
func checkFeatures(
    flags: UInt16, versionNeeded: UInt16, method: ZIPCompressionMethod, path: String, at offset: UInt64
) throws {
    let allowed: UInt16 = 0x0808 | (method == .deflate ? 0x0006 : 0)
    guard flags & ~allowed == 0 else {
        throw ZIPError.unsupported("general-purpose flags 0x\(String(flags, radix: 16))", path: path, at: offset)
    }
    guard versionNeeded & 0xFF <= 45 else {
        throw ZIPError.unsupported("needs ZIP version \(versionNeeded & 0xFF)", path: path, at: offset)
    }
}

/// The sizes of a local header whose ZIP64 field replaces those marked as
/// ZIP64. The field should carry both sizes, unpacked first, but some tools
/// write only the marked one.
func localZIP64Sizes(
    _ field: Data, compressed: UInt32, size: UInt32, path: String, at offset: UInt64
) throws -> (compressed: UInt64, size: UInt64) {
    var values = FieldReader(field, at: offset)
    let both = values.remaining >= 16
    guard both || (values.remaining >= 8 && (compressed != .max || size != .max)) else {
        throw ZIPError.corrupt("ZIP64 field lacks a size", path: path, at: offset)
    }
    let wideSize = both || size == .max ? try values.u64() : UInt64(size)
    let wideCompressed = both || compressed == .max ? try values.u64() : UInt64(compressed)
    return (wideCompressed, wideSize)
}

struct ExtraFields {
    var unicodePath: String?
    /// The ZIP64 extended information field.
    var zip64: Data?

    init(_ extra: Data, rawName: Data, at offset: UInt64, name: String?) throws {
        var fields = FieldReader(extra, at: offset)
        while fields.remaining > 0 {
            guard fields.remaining >= 4 else { throw ZIPError.corrupt("truncated extra field", path: name, at: offset) }
            let id = try fields.u16()
            let length = Int(try fields.u16())
            guard length <= fields.remaining else {
                throw ZIPError.corrupt("extra field runs past its header", path: name, at: offset)
            }
            let payload = try fields.take(length)
            switch id {
            case 0x0001:
                guard zip64 == nil else { throw ZIPError.corrupt("two ZIP64 extra fields", path: name, at: offset) }
                zip64 = payload
            case 0x0017, 0x9901: throw ZIPError.unsupported("encrypted entry", path: name, at: offset)
            case 0x7075 where payload.count >= 5:
                // Info-ZIP Unicode path: only authoritative while its CRC matches the stored name.
                var unicode = FieldReader(payload, at: offset)
                let version = try unicode.take(1).first
                let nameCRC = try unicode.u32()
                if version == 1, nameCRC == CRC32.checksum(rawName) {
                    guard let decoded = String(data: try unicode.take(unicode.remaining), encoding: .utf8) else {
                        throw ZIPError.corrupt("invalid Unicode path field", path: name, at: offset)
                    }
                    unicodePath = decoded
                }
            default: break
            }
        }
    }
}

private struct CentralRecord {
    let name: String
    let components: [Substring]
    let flags: UInt16
    let method: ZIPCompressionMethod
    let crc: UInt32
    let compressedSize: UInt64
    let size: UInt64
    let localOffset: UInt64
    let recordOffset: UInt64
    var entry: ZIPEntry?
    var span: Range<UInt64> = 0..<0

    static let encryptionFlags: UInt16 = 0x0001 | 0x0040 | 0x2000

    static func parseAll(_ end: EndRecord, reader: BoundedReader, profile: ZIPReadProfile) throws -> [CentralRecord] {
        let limits = profile.limits
        var records: [CentralRecord] = []
        records.reserveCapacity(end.entryCount)
        var paths = PathIndex(rule: profile.collisions)
        var total: UInt64 = 0
        var cursor = end.directoryOffset
        let directoryEnd = end.directoryEnd
        for index in 0..<end.entryCount {
            try Task.checkCancellation()
            guard directoryEnd - cursor >= 46 else {
                throw ZIPError.corrupt("central directory ends early", at: cursor)
            }
            var fixed = FieldReader(try reader.read(cursor, 46, "central directory record"), at: cursor)
            guard try fixed.u32() == Signature.central else {
                throw ZIPError.corrupt("bad central directory signature", at: cursor)
            }
            let madeBy = try fixed.u16()
            let needed = try fixed.u16()
            let flags = try fixed.u16()
            let methodCode = try fixed.u16()
            let time = try fixed.u16()
            let date = try fixed.u16()
            let crc = try fixed.u32()
            let compressed = try fixed.u32()
            let uncompressed = try fixed.u32()
            let nameLength = Int(try fixed.u16())
            let extraLength = Int(try fixed.u16())
            let commentLength = Int(try fixed.u16())
            let diskStart = try fixed.u16()
            try fixed.skip(2)
            let external = try fixed.u32()
            let localOffset = try fixed.u32()
            let variable = nameLength + extraLength + commentLength
            guard directoryEnd - cursor - 46 >= UInt64(variable) else {
                throw ZIPError.corrupt("central directory record runs past the directory", at: cursor)
            }
            var tail = FieldReader(try reader.read(cursor + 46, variable, "central directory record"), at: cursor + 46)
            let rawName = try tail.take(nameLength)
            let extra = try tail.take(extraLength)
            let lossyName = String(decoding: rawName, as: UTF8.self)

            if flags & encryptionFlags != 0 {
                throw ZIPError.unsupported("encrypted entry", path: lossyName, at: cursor)
            }
            let fields = try ExtraFields(extra, rawName: rawName, at: cursor + 46 + UInt64(nameLength), name: lossyName)
            let wide =
                compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF
                || diskStart == 0xFFFF
            if (wide || fields.zip64 != nil) && !profile.zip64 {
                throw ZIPError.unsupported("ZIP64 entry", path: lossyName, at: cursor)
            }
            // The ZIP64 field holds, in this order, only the values marked as ZIP64.
            var replacement = FieldReader(fields.zip64 ?? Data(), at: cursor)
            func value(_ short: UInt32) throws -> UInt64 {
                guard short == 0xFFFF_FFFF else { return UInt64(short) }
                guard replacement.remaining >= 8 else {
                    throw ZIPError.corrupt("ZIP64 field lacks a value", path: lossyName, at: cursor)
                }
                return try replacement.u64()
            }
            let uncompressedSize = try value(uncompressed)
            let compressedSize = try value(compressed)
            let localHeaderOffset = try value(localOffset)
            var startDisk = UInt32(diskStart)
            if diskStart == 0xFFFF {
                guard replacement.remaining >= 4 else {
                    throw ZIPError.corrupt("ZIP64 field lacks a value", path: lossyName, at: cursor)
                }
                startDisk = try replacement.u32()
            }
            guard startDisk == 0 else { throw ZIPError.unsupported("multi-part archive", path: lossyName, at: cursor) }
            let method: ZIPCompressionMethod
            switch methodCode {
            case 0: method = .stored
            case 8:
                guard profile.inflater != nil else {
                    throw ZIPError.unsupported("Deflate is not enabled in this profile", path: lossyName, at: cursor)
                }
                method = .deflate
            default: throw ZIPError.unsupported("compression method \(methodCode)", path: lossyName, at: cursor)
            }
            try checkFeatures(flags: flags, versionNeeded: needed, method: method, path: lossyName, at: cursor)

            let name = try EntryPath.decode(
                rawName, utf8Flag: flags & 0x0800 != 0, unicodePath: fields.unicodePath, legacy: profile.legacyNames,
                at: cursor)
            let components = try EntryPath.components(of: name, rule: profile.paths)
            let pathBytes = components.reduce(max(components.count - 1, 0)) { $0 + $1.utf8.count }
            guard pathBytes <= limits.maximumPathBytes, components.count <= limits.maximumPathDepth else {
                throw ZIPError.limit("entry path is too long or too deep", path: name)
            }
            let isDirectory = name.hasSuffix("/") || (profile.paths == .normalizing && name.hasSuffix("\\"))
            let host = madeBy >> 8
            let fileType = host == 3 || host == 19 ? (external >> 16) & 0o170000 : 0
            let isLink = !isDirectory && fileType == 0o120000
            guard [0, 0o100000, 0o040000, 0o120000].contains(fileType) else {
                throw ZIPError.unsupported("device, pipe or socket entry", path: name, at: cursor)
            }
            if isDirectory, uncompressedSize != 0 {
                throw ZIPError.corrupt("folder entry has contents", path: name, at: cursor)
            }
            if method == .stored, compressedSize != uncompressedSize {
                throw ZIPError.corrupt("stored entry sizes differ", path: name, at: cursor)
            }
            if components.isEmpty, !isDirectory {
                throw ZIPError(.unsafePath, "unsafe entry name", path: name)
            }
            let size = uncompressedSize
            guard size <= limits.maximumEntryBytes else {
                throw ZIPError.limit("entry unpacks to \(size) bytes, at most \(limits.maximumEntryBytes)", path: name)
            }
            total = try checkedSum(total, size)
            guard total <= limits.maximumTotalBytes else {
                throw ZIPError.limit("more than \(limits.maximumTotalBytes) bytes unpacked")
            }
            let (bound, overflow) = compressedSize.multipliedReportingOverflow(by: limits.maximumRatio)
            if size > limits.ratioThreshold, !overflow, size > bound {
                throw ZIPError.limit("entry unpacks to over \(limits.maximumRatio) times its size", path: name)
            }
            if !components.isEmpty {
                try paths.insert(components, isDirectory: isDirectory, name: name)
            }

            var record = CentralRecord(
                name: name, components: components, flags: flags, method: method, crc: crc,
                compressedSize: compressedSize, size: size, localOffset: localHeaderOffset, recordOffset: cursor)
            if !components.isEmpty {
                record.entry = ZIPEntry(
                    name: name, path: components.joined(separator: "/"),
                    kind: isDirectory ? .directory : isLink ? .symbolicLink : .file, method: method, crc32: crc,
                    compressedSize: compressedSize, size: size, modified: ZIPDOSDateTime(time: time, date: date),
                    versionMadeBy: madeBy, externalAttributes: external, index: index,
                    localHeaderOffset: localHeaderOffset, dataOffset: 0)
            }
            records.append(record)
            cursor += 46 + UInt64(variable)
        }
        guard cursor == directoryEnd else {
            throw ZIPError.corrupt("central directory size does not match its records", at: cursor)
        }
        return records
    }
}

extension [CentralRecord] {
    fileprivate mutating func checkLocalHeaders(
        reader: BoundedReader, directoryOffset: UInt64, profile: ZIPReadProfile
    ) throws {
        var publicIndex = 0
        for index in indices {
            try Task.checkCancellation()
            let record = self[index]
            let offset = record.localOffset
            let name = record.name
            guard directoryOffset >= 30, offset <= directoryOffset - 30 else {
                throw ZIPError.corrupt("local header out of range", path: name, at: offset)
            }
            var fixed = FieldReader(try reader.read(offset, 30, "local header"), at: offset)
            guard try fixed.u32() == Signature.local else {
                throw ZIPError.corrupt("bad local header signature", path: name, at: offset)
            }
            let needed = try fixed.u16()
            let flags = try fixed.u16()
            let method = try fixed.u16()
            try fixed.skip(4)
            let crc = try fixed.u32()
            let compressed = try fixed.u32()
            let uncompressed = try fixed.u32()
            let nameLength = Int(try fixed.u16())
            let extraLength = Int(try fixed.u16())
            let dataOffset = offset + 30 + UInt64(nameLength + extraLength)
            guard dataOffset <= directoryOffset else {
                throw ZIPError.corrupt("local header runs into the central directory", path: name, at: offset)
            }
            var tail = FieldReader(
                try reader.read(offset + 30, nameLength + extraLength, "local header"), at: offset + 30)
            let rawName = try tail.take(nameLength)
            let fields = try ExtraFields(
                try tail.take(extraLength), rawName: rawName, at: offset + 30 + UInt64(nameLength), name: name)
            if flags & CentralRecord.encryptionFlags != 0 {
                throw ZIPError.unsupported("encrypted entry", path: name, at: offset)
            }
            if fields.zip64 != nil && !profile.zip64 {
                throw ZIPError.unsupported("ZIP64 entry", path: name, at: offset)
            }
            let localName = try EntryPath.decode(
                rawName, utf8Flag: flags & 0x0800 != 0, unicodePath: fields.unicodePath, legacy: profile.legacyNames,
                at: offset)
            guard method == record.method.rawValue, (flags ^ record.flags) & 0x0008 == 0,
                (try? EntryPath.components(of: localName, rule: profile.paths)) == record.components
            else {
                throw ZIPError.corrupt("local header differs from the central directory", path: name, at: offset)
            }
            try checkFeatures(flags: flags, versionNeeded: needed, method: record.method, path: name, at: offset)
            let usesDescriptor = flags & 0x0008 != 0
            // A local ZIP64 field carries both sizes, unpacked first, when either is marked.
            var localSizes = (compressed: UInt64(compressed), size: UInt64(uncompressed))
            if let zip64 = fields.zip64, compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF {
                localSizes = try localZIP64Sizes(
                    zip64, compressed: compressed, size: uncompressed, path: name, at: offset)
            } else if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF {
                guard profile.zip64 else { throw ZIPError.unsupported("ZIP64 entry", path: name, at: offset) }
                throw ZIPError.corrupt("ZIP64 sizes without a ZIP64 field", path: name, at: offset)
            }
            let matches = { (value: UInt64, expected: UInt64) in
                value == expected || (usesDescriptor && value == 0)
            }
            guard matches(UInt64(crc), UInt64(record.crc)), matches(localSizes.compressed, record.compressedSize),
                matches(localSizes.size, record.size)
            else {
                throw ZIPError.corrupt("local header differs from the central directory", path: name, at: offset)
            }
            let dataEnd = try checkedSum(dataOffset, record.compressedSize, at: dataOffset)
            guard dataEnd <= directoryOffset else {
                throw ZIPError.corrupt("entry data runs into the central directory", path: name, at: dataOffset)
            }
            var end = dataEnd
            if usesDescriptor {
                end += try descriptorLength(
                    record, at: dataEnd, limit: directoryOffset, wideFirst: fields.zip64 != nil, reader: reader)
            }
            self[index].span = offset..<end
            if let entry = record.entry {
                self[index].entry = ZIPEntry(
                    name: entry.name, path: entry.path, kind: entry.kind, method: entry.method, crc32: entry.crc32,
                    compressedSize: entry.compressedSize, size: entry.size, modified: entry.modified,
                    versionMadeBy: entry.versionMadeBy, externalAttributes: entry.externalAttributes,
                    index: publicIndex, localHeaderOffset: offset, dataOffset: dataOffset)
                publicIndex += 1
            }
        }
        // Entries that share or overlap bytes are a zip bomb technique.
        let spans = map(\.span).sorted { $0.lowerBound < $1.lowerBound }
        for (previous, next) in zip(spans, spans.dropFirst()) where next.lowerBound < previous.upperBound {
            throw ZIPError.corrupt("entries overlap", at: next.lowerBound)
        }
    }

    /// The data descriptor after an entry, with or without its signature,
    /// must repeat the central directory's CRC-32 and sizes. ZIP64 entries
    /// write the sizes with 8 bytes each.
    private func descriptorLength(
        _ record: CentralRecord, at offset: UInt64, limit: UInt64, wideFirst: Bool, reader: BoundedReader
    ) throws -> UInt64 {
        let available = Int(Swift.min(24, limit - offset))
        let bytes = try reader.read(offset, available, "data descriptor")
        func matches(_ start: Int, wide: Bool) -> Bool {
            guard bytes.count - start >= (wide ? 20 : 12) else { return false }
            var fields = FieldReader(bytes.subdata(in: (bytes.startIndex + start)..<bytes.endIndex), at: offset)
            func size() -> UInt64? { wide ? try? fields.u64() : (try? fields.u32()).map(UInt64.init) }
            return (try? fields.u32()) == record.crc && size() == record.compressedSize && size() == record.size
        }
        var head = FieldReader(bytes, at: offset)
        let signed = (try? head.u32()) == Signature.descriptor
        for wide in wideFirst ? [true, false] : [false, true] {
            let length: UInt64 = wide ? 20 : 12
            if signed, matches(4, wide: wide) { return length + 4 }
            if matches(0, wide: wide) { return length }
        }
        throw ZIPError.corrupt("data descriptor does not match the central directory", path: record.name, at: offset)
    }
}
