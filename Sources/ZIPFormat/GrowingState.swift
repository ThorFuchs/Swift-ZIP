import Foundation

/// What a growing reader found out about an entry once all of its bytes
/// matched their size and CRC-32.
public struct ZIPCompletedEntry: Sendable, Hashable {
    /// The entry as its local header describes it.
    public let entry: ZIPLocalEntry
    /// The CRC-32 of the unpacked bytes.
    public let crc32: UInt32
    /// Stored bytes.
    public let compressedSize: UInt64
    /// Unpacked bytes.
    public let size: UInt64
    /// The offset after the entry and its data descriptor.
    public let nextOffset: UInt64
}

/// An entry's checked end; also for folder entries that name the archive root,
/// which aren't delivered.
struct EntryEnd {
    let crc32: UInt32
    let compressedSize: UInt64
    let size: UInt64
    let nextOffset: UInt64
}

/// Whether `bytes`, the four at `offset`, start the central directory or an
/// end record instead of an entry.
func isCentralDirectory(_ bytes: Data, at offset: UInt64) throws -> Bool {
    var head = FieldReader(bytes, at: offset)
    switch try head.u32() {
    case 0x0403_4b50: return false
    case 0x0201_4b50, 0x0605_4b50, 0x0606_4b50, 0x0706_4b50: return true
    default: throw ZIPError.corrupt("expected a local header", at: offset)
    }
}

/// The part of a growing read that doesn't touch the source or the sinks,
/// shared by the synchronous and the asynchronous reader.
struct GrowingState {
    let profile: ZIPReadProfile
    private(set) var checkpoint: ZIPGrowingReader.Checkpoint
    private var index: PathIndex
    // The entry whose path is in the index but which isn't delivered yet.
    private var indexedOffset: UInt64?

    init(profile: ZIPReadProfile, checkpoint: ZIPGrowingReader.Checkpoint) throws {
        self.profile = profile
        self.checkpoint = checkpoint
        index = PathIndex(rule: profile.collisions)
        for path in checkpoint.paths {
            let isDirectory = path.hasSuffix("/")
            let components = (isDirectory ? path.dropLast() : Substring(path)).split(
                separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty }) else {
                throw ZIPError(.invalidEntry, "checkpoint holds an invalid path", path: path)
            }
            try index.insert(components, isDirectory: isDirectory, name: path)
        }
    }

    /// Checks an entry's path and declared sizes before it gets a sink.
    mutating func admit(_ header: LocalHeader) throws {
        let limits = profile.limits
        guard checkpoint.entries < limits.maximumEntries else {
            throw ZIPError.limit("more than \(limits.maximumEntries) entries")
        }
        if let components = header.components, indexedOffset != header.offset {
            try index.insert(components, isDirectory: header.isDirectory, name: header.name)
            indexedOffset = header.offset
        }
        guard let size = header.size, let compressed = header.compressedSize else { return }
        guard size <= limits.maximumEntryBytes else {
            throw ZIPError.limit(
                "entry unpacks to \(size) bytes, at most \(limits.maximumEntryBytes)", path: header.name)
        }
        guard try checkedSum(checkpoint.unpackedBytes, size) <= limits.maximumTotalBytes else {
            throw ZIPError.limit("more than \(limits.maximumTotalBytes) bytes unpacked")
        }
        let (bound, overflow) = compressed.multipliedReportingOverflow(by: limits.maximumRatio)
        if size > limits.ratioThreshold, !overflow, size > bound {
            throw ZIPError.limit("entry unpacks to over \(limits.maximumRatio) times its size", path: header.name)
        }
    }

    /// Unpacks `chunk`, the entry's next stored bytes, and hands each piece to `output`.
    func unpack(_ chunk: Data, of progress: Progress, output: (UnsafeRawBufferPointer) throws -> Void) throws {
        let header = progress.header
        let limits = profile.limits
        let name = header.name
        let maximum = header.size ?? limits.maximumEntryBytes
        let budget = limits.maximumTotalBytes - min(limits.maximumTotalBytes, checkpoint.unpackedBytes)
        func deliver(_ bytes: UnsafeRawBufferPointer) throws {
            try Task.checkCancellation()
            progress.produced += UInt64(bytes.count)
            let produced = progress.produced
            guard produced <= maximum else {
                throw header.size == nil
                    ? ZIPError.limit("entry unpacks to more than \(maximum) bytes", path: name)
                    : ZIPError.corrupt("entry unpacks to more bytes than declared", path: name)
            }
            guard produced <= budget else {
                throw ZIPError.limit("more than \(limits.maximumTotalBytes) bytes unpacked")
            }
            let consumed = progress.position - header.dataOffset + UInt64(chunk.count)
            let (bound, overflow) = consumed.multipliedReportingOverflow(by: limits.maximumRatio)
            if header.size == nil, produced > limits.ratioThreshold, !overflow, produced > bound {
                throw ZIPError.limit("entry unpacks to over \(limits.maximumRatio) times its size", path: name)
            }
            progress.crc.update(bytes)
            try output(bytes)
        }
        guard let decompressor = progress.decompressor else {
            if !chunk.isEmpty { try chunk.withUnsafeBytes(deliver) }
            progress.position += UInt64(chunk.count)
            progress.finished = progress.position == header.dataEnd
            return
        }
        // Deflate ends by itself, also when a descriptor carries the sizes.
        let result = try chunk.withUnsafeBytes { try decompressor.decompress($0, output: deliver) }
        progress.position += UInt64(result.consumed)
        progress.finished = result.finished
        if result.finished {
            if let end = header.dataEnd, progress.position != end {
                throw ZIPError.corrupt("data after the end of the Deflate stream", path: name)
            }
        } else if chunk.isEmpty {
            throw ZIPError.corrupt("Deflate stream is truncated", path: name)
        } else if result.consumed < chunk.count {
            throw ZIPError.corrupt("Deflate stream made no progress", path: name)
        }
    }

    mutating func commit(_ header: LocalHeader, _ completed: EntryEnd) {
        checkpoint.offset = completed.nextOffset
        indexedOffset = nil
        guard let components = header.components else { return }
        if profile.collisions != .unchecked {
            let path = components.joined(separator: "/")
            checkpoint.paths.append(header.isDirectory ? path + "/" : path)
        }
        checkpoint.entries += 1
        checkpoint.unpackedBytes += completed.size
    }
}

/// How far an entry is unpacked, kept between reads while its bytes arrive.
final class Progress {
    let header: LocalHeader
    let decompressor: (any ZIPDecompressor)?
    var crc = CRC32()
    var produced: UInt64 = 0
    var position: UInt64
    /// Whether all of the entry's bytes are unpacked.
    var finished: Bool

    init(_ header: LocalHeader, profile: ZIPReadProfile) throws {
        self.header = header
        position = header.dataOffset
        if header.method == .deflate, let inflater = profile.inflater {
            decompressor = try inflater()
            finished = false
        } else {
            decompressor = nil
            finished = header.dataEnd == header.dataOffset
        }
    }

    /// How many bytes to unpack next, or `nil` when they aren't there yet.
    /// Zero when a Deflate stream must end without more input.
    func nextLength(available: UInt64) -> Int? {
        let end = header.dataEnd ?? available
        if position < end { return Int(min(65_536, end - position)) }
        return header.dataEnd == nil ? nil : 0
    }

    /// Checks sizes, CRC-32 and descriptor of an entry that is all unpacked.
    ///
    /// - Returns: `nil` when the descriptor isn't all there yet.
    func complete(reader: BoundedReader, available: UInt64) throws -> EntryEnd? {
        let compressed = position - header.dataOffset
        var next = position
        if header.usesDescriptor {
            guard
                let length = try descriptorLength(
                    reader, at: position, available: available, wide: header.zip64, crc: crc.value,
                    compressed: compressed, size: produced, path: header.name)
            else { return nil }
            next += length
        }
        if let size = header.size, produced != size {
            throw ZIPError.corrupt("entry unpacks to a different size than declared", path: header.name)
        }
        if let expected = header.crc32, crc.value != expected {
            throw ZIPError(.checksumMismatch, "CRC-32 does not match", path: header.name)
        }
        return EntryEnd(crc32: crc.value, compressedSize: compressed, size: produced, nextOffset: next)
    }
}

/// A local header and what follows from it.
final class LocalHeader {
    let name: String
    let components: [Substring]?
    let isDirectory: Bool
    let method: ZIPCompressionMethod
    let usesDescriptor: Bool
    let zip64: Bool
    let crc32: UInt32?
    let compressedSize: UInt64?
    let size: UInt64?
    let offset: UInt64
    let dataOffset: UInt64
    let entry: ZIPLocalEntry?

    /// Where the entry's bytes end, when the header names their size.
    let dataEnd: UInt64?

    /// Parses the header at `offset`, or `nil` when it isn't all there yet.
    init?(_ reader: BoundedReader, at offset: UInt64, available: UInt64, profile: ZIPReadProfile) throws {
        guard available - offset >= 30 else { return nil }
        var fixed = FieldReader(try reader.read(offset, 30, "local header"), at: offset)
        try fixed.skip(4)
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
        guard available - offset - 30 >= UInt64(nameLength + extraLength) else { return nil }
        var tail = FieldReader(try reader.read(offset + 30, nameLength + extraLength, "local header"), at: offset + 30)
        let rawName = try tail.take(nameLength)
        let lossyName = String(decoding: rawName, as: UTF8.self)
        let limits = profile.limits

        if flags & (0x0001 | 0x0040 | 0x2000) != 0 {
            throw ZIPError.unsupported("encrypted entry", path: lossyName, at: offset)
        }
        let fields = try ExtraFields(
            try tail.take(extraLength), rawName: rawName, at: offset + 30 + UInt64(nameLength), name: lossyName)
        switch methodCode {
        case 0: method = .stored
        case 8:
            guard profile.inflater != nil else {
                throw ZIPError.unsupported("Deflate is not enabled in this profile", path: lossyName, at: offset)
            }
            method = .deflate
        default: throw ZIPError.unsupported("compression method \(methodCode)", path: lossyName, at: offset)
        }
        try checkFeatures(flags: flags, versionNeeded: needed, method: method, path: lossyName, at: offset)
        let wide = compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF
        if (wide || fields.zip64 != nil) && !profile.zip64 {
            throw ZIPError.unsupported("ZIP64 entry", path: lossyName, at: offset)
        }
        usesDescriptor = flags & 0x0008 != 0
        zip64 = fields.zip64 != nil
        var sizes = (compressed: UInt64(compressed), size: UInt64(uncompressed))
        if wide {
            guard let field = fields.zip64 else {
                throw ZIPError.corrupt("ZIP64 sizes without a ZIP64 field", path: lossyName, at: offset)
            }
            sizes = try localZIP64Sizes(field, compressed: compressed, size: uncompressed, path: lossyName, at: offset)
        }
        if usesDescriptor && method == .stored && sizes.compressed == 0 {
            throw ZIPError.unsupported(
                "stored entry with a data descriptor can't be read before the archive is complete", path: lossyName,
                at: offset)
        }

        name = try EntryPath.decode(
            rawName, utf8Flag: flags & 0x0800 != 0, unicodePath: fields.unicodePath,
            legacy: profile.legacyNames, at: offset)
        let parts = try EntryPath.components(of: name, rule: profile.paths)
        let pathBytes = parts.reduce(max(parts.count - 1, 0)) { $0 + $1.utf8.count }
        guard pathBytes <= limits.maximumPathBytes, parts.count <= limits.maximumPathDepth else {
            throw ZIPError.limit("entry path is too long or too deep", path: name)
        }
        isDirectory = name.hasSuffix("/") || (profile.paths == .normalizing && name.hasSuffix("\\"))
        if parts.isEmpty, !isDirectory { throw ZIPError(.unsafePath, "unsafe entry name", path: name) }
        components = parts.isEmpty ? nil : parts
        // Sizes in the header count unless a descriptor replaces them; then they may be zero.
        // A stored entry has no other end than the size in its header, and its
        // descriptor must confirm it.
        let known = !usesDescriptor || method == .stored
        if usesDescriptor, method == .stored, sizes.size == 0 { sizes.size = sizes.compressed }
        crc32 = usesDescriptor ? nil : crc
        compressedSize = known ? sizes.compressed : nil
        size = known ? sizes.size : nil
        if known, method == .stored, sizes.compressed != sizes.size {
            throw ZIPError.corrupt("stored entry sizes differ", path: name, at: offset)
        }
        if isDirectory, known, sizes.size != 0 {
            throw ZIPError.corrupt("folder entry has contents", path: name, at: offset)
        }
        self.offset = offset
        dataOffset = offset + 30 + UInt64(nameLength + extraLength)
        dataEnd = try compressedSize.map {
            try checkedSum(offset + 30 + UInt64(nameLength + extraLength), $0, at: offset)
        }
        entry =
            parts.isEmpty
            ? nil
            : ZIPLocalEntry(
                name: name, path: parts.joined(separator: "/"), isDirectory: isDirectory, method: method,
                modified: ZIPDOSDateTime(time: time, date: date), offset: offset, crc32: crc32,
                compressedSize: compressedSize, size: size, flags: flags, usesDataDescriptor: usesDescriptor,
                usesZIP64: zip64)
    }
}

/// Reads the data descriptor at `offset`, with or without its signature, 4- or
/// 8-byte sizes, and checks it against what the entry unpacked to.
///
/// - Returns: Its length, or `nil` when it isn't all there yet.
private func descriptorLength(
    _ reader: BoundedReader, at offset: UInt64, available: UInt64, wide: Bool, crc: UInt32, compressed: UInt64,
    size: UInt64, path: String
) throws -> UInt64? {
    let plain = wide ? 20 : 12
    let present = available - min(available, offset)
    let bytes = try reader.read(offset, Int(min(present, UInt64(plain + 4))), "data descriptor")
    guard bytes.count >= 4 else { return nil }
    var head = FieldReader(bytes, at: offset)
    let signed = try head.u32() == 0x0807_4b50
    // An unsigned descriptor starts with the CRC-32, which can equal the signature.
    let unsigned = !signed || crc == 0x0807_4b50
    func matches(_ start: Int) throws -> Bool {
        guard bytes.count >= start + plain else { return false }
        var fields = FieldReader(bytes, at: offset)
        try fields.skip(start)
        let found = (
            crc: try fields.u32(), compressed: wide ? try fields.u64() : UInt64(try fields.u32()),
            size: wide ? try fields.u64() : UInt64(try fields.u32())
        )
        return found == (crc, compressed, size)
    }
    let plainMatches = try unsigned && matches(0)
    let signedMatches = try signed && matches(4)
    if plainMatches && signed && bytes.count < plain + 4 {
        // Both layouts are still possible while the bytes so far continue as
        // the signed one; don't guess where the entry ends.
        var expected = Data()
        expected.appendLE(crc)
        if wide {
            expected.appendLE(compressed)
            expected.appendLE(size)
        } else {
            expected.appendLE(UInt32(truncatingIfNeeded: compressed))
            expected.appendLE(UInt32(truncatingIfNeeded: size))
        }
        if bytes.dropFirst(4).elementsEqual(expected.prefix(bytes.count - 4)) { return nil }
    }
    if plainMatches && signedMatches {
        throw ZIPError.unsupported("ambiguous data descriptor", path: path, at: offset)
    }
    if plainMatches { return UInt64(plain) }
    if signedMatches { return UInt64(plain + 4) }
    guard bytes.count >= (signed ? plain + 4 : plain) else { return nil }
    throw ZIPError.corrupt("data descriptor does not match the entry", path: path, at: offset)
}
