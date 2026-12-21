import Foundation

/// An entry as its local header describes it, read by ``ZIPGrowingReader``
/// before the archive's central directory exists.
public struct ZIPLocalEntry: Sendable, Hashable {
    /// The entry's name as stored, decoded.
    public let name: String
    /// The checked relative path: components joined by `/`, no trailing `/`.
    public let path: String
    /// Whether the entry is a folder. Local headers carry no host
    /// attributes, so symbolic links can't be told apart from files here.
    public let isDirectory: Bool
    /// How its bytes are stored.
    public let method: ZIPCompressionMethod
    /// The stored modification time.
    public let modified: ZIPDOSDateTime
    /// The offset of the local header.
    public let offset: UInt64
    /// The CRC-32 and sizes from the local header; `nil` when a data
    /// descriptor after the bytes carries them.
    public let crc32: UInt32?
    public let compressedSize: UInt64?
    public let size: UInt64?
}

/// Reads a ZIP archive that is still being written or downloaded, entry by
/// entry from the front, without its central directory.
///
/// Each call to ``read(_:into:)`` reads the entries that are complete in the
/// source as it is now and stops where the bytes end or where the central
/// directory starts. The reader remembers where it stopped, how many
/// entries and bytes it delivered and which paths it saw, so the next call
/// with a longer source carries on there, and ``checkpoint`` lets a later
/// process do the same. An entry that is cut off stays open with its sink
/// and continues on the next call.
///
/// The reader applies the profile's paths, collisions, limits, methods and
/// ZIP64 setting to every local header, and checks sizes and CRC-32 while it
/// unpacks. It can't see what only the central directory says, so once the
/// archive is complete, open it with ``ZIPReader`` for the final check.
/// Stored entries with a data descriptor have no recognizable end and are
/// refused; archives written by a tool for streaming use Deflate for those.
///
/// ```swift
/// let growing = ZIPGrowingReader(profile: .storeAndDeflate)
/// while true {
///     let stop = try growing.read(ZIPFileSource(url: partialURL)) { entry in MySink(entry.path) }
///     if case .centralDirectory = stop { break }
///     try await download.waitForMoreBytes()
/// }
/// let final = try ZIPReader(ZIPFileSource(url: partialURL), profile: .storeAndDeflate)
/// ```
public final class ZIPGrowingReader {
    /// Where a read stopped.
    public enum Stop: Sendable, Hashable {
        /// The bytes end inside the entry or structure at `offset`.
        case needsMoreBytes(at: UInt64)
        /// All local entries are read; the central directory starts at `offset`.
        case centralDirectory(at: UInt64)
    }

    /// The state between reads, to continue in another process.
    public struct Checkpoint: Sendable, Hashable, Codable {
        /// Where the next local header starts.
        public var offset: UInt64
        /// Entries delivered so far.
        public var entries: Int
        /// Unpacked bytes delivered so far.
        public var unpackedBytes: UInt64
        /// Every path so far, folders with a trailing `/`, for the collision check.
        public var paths: [String]

        /// The start of an archive.
        public static var start: Checkpoint { Checkpoint(offset: 0, entries: 0, unpackedBytes: 0, paths: []) }

        /// Creates a checkpoint.
        public init(offset: UInt64, entries: Int, unpackedBytes: UInt64, paths: [String]) {
            self.offset = offset
            self.entries = entries
            self.unpackedBytes = unpackedBytes
            self.paths = paths
        }
    }

    /// The profile every entry is checked against.
    public let profile: ZIPReadProfile
    /// Where the reader stands; it changes only after an entry was delivered.
    public private(set) var checkpoint: Checkpoint
    private var index: PathIndex
    // The entry whose path is in the index but which isn't delivered yet.
    private var indexedOffset: UInt64?
    // An entry whose bytes ended before its end.
    private var open: Progress?

    /// A reader starting at `checkpoint`.
    ///
    /// - Throws: ``ZIPError`` when the checkpoint's paths break the profile.
    public init(profile: ZIPReadProfile = .stored, checkpoint: Checkpoint = .start) throws {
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

    /// Reads every entry that is complete in `source` from ``checkpoint`` on.
    ///
    /// `makeSink` is called once for each entry when its header passed the
    /// checks; return `nil` to check the entry without keeping its bytes.
    /// The sink gets ``ZIPEntrySink/finish()`` once size and CRC-32 matched,
    /// or ``ZIPEntrySink/abort()`` when the entry failed.
    ///
    /// An entry whose bytes are only partly there yet stays open: the sink
    /// keeps what it got, and the next call continues where the bytes ended,
    /// so a large entry is unpacked once however often the source grows. The
    /// next source must hold the same bytes as this one, followed by more.
    /// Entries with their sizes in the local header wait until all their
    /// bytes are there. ``abandon()`` aborts an open entry.
    ///
    /// - Returns: Where the read stopped.
    /// - Throws: ``ZIPError`` for damage, unsupported features or exceeded
    ///   limits, an error from `makeSink` or a sink, or `CancellationError`.
    ///   The checkpoint stays at the last delivered entry; to retry, start a
    ///   new reader from it.
    @discardableResult
    public func read(
        _ source: any ZIPByteSource, into makeSink: (ZIPLocalEntry) throws -> (any ZIPEntrySink)? = { _ in nil }
    ) throws -> Stop {
        let available = source.count
        let reader = BoundedReader(source: source, size: available)
        while true {
            try Task.checkCancellation()
            let offset = checkpoint.offset
            let progress: Progress
            if let open, open.header.offset == offset {
                progress = open
            } else {
                abandon()
                guard available >= offset, available - offset >= 4 else { return .needsMoreBytes(at: offset) }
                var head = FieldReader(try reader.read(offset, 4, "signature"), at: offset)
                switch try head.u32() {
                case 0x0403_4b50: break
                case 0x0201_4b50, 0x0605_4b50, 0x0606_4b50: return .centralDirectory(at: offset)
                default: throw ZIPError.corrupt("expected a local header", at: offset)
                }
                guard let header = try LocalHeader(reader, at: offset, available: available, profile: profile) else {
                    return .needsMoreBytes(at: offset)
                }
                if let end = header.knownEnd, end > available { return .needsMoreBytes(at: offset) }
                try checkLimits(header)
                let sink = try header.entry.flatMap(makeSink)
                progress = try Progress(header, sink: sink, profile: profile)
            }
            let next: UInt64?
            do {
                next = try unpack(progress, reader: reader, available: available)
                if next != nil {
                    open = nil
                    try progress.sink?.finish()
                }
            } catch {
                open = nil
                progress.sink?.abort()
                throw error
            }
            guard let next else {
                open = progress
                return .needsMoreBytes(at: offset)
            }
            commit(progress.header, unpacked: progress.produced, next: next)
        }
    }

    /// Aborts the entry that a read left open, if any; the next read starts
    /// it again from its local header.
    public func abandon() {
        open?.sink?.abort()
        open = nil
    }

    deinit { open?.sink?.abort() }

    private func checkLimits(_ header: LocalHeader) throws {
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

    private func commit(_ header: LocalHeader, unpacked: UInt64, next: UInt64) {
        checkpoint.offset = next
        indexedOffset = nil
        guard let components = header.components else { return }
        let path = components.joined(separator: "/")
        checkpoint.paths.append(header.isDirectory ? path + "/" : path)
        checkpoint.entries += 1
        checkpoint.unpackedBytes += unpacked
    }

    /// Unpacks the entry's bytes, as far as they are there, into its sink and
    /// checks its descriptor.
    ///
    /// - Returns: The offset after the entry, or `nil` when the bytes end first.
    private func unpack(_ progress: Progress, reader: BoundedReader, available: UInt64) throws -> UInt64? {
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
            let consumed = progress.position - header.dataOffset + progress.inFlight
            let (bound, overflow) = consumed.multipliedReportingOverflow(by: limits.maximumRatio)
            if header.size == nil, produced > limits.ratioThreshold, !overflow, produced > bound {
                throw ZIPError.limit("entry unpacks to over \(limits.maximumRatio) times its size", path: name)
            }
            progress.crc.update(bytes)
            try progress.sink?.write(bytes)
        }

        if let decompressor = progress.decompressor {
            // Deflate ends by itself, also when a descriptor carries the sizes.
            let end = header.compressedSize.map { header.dataOffset + $0 } ?? available
            while !progress.finished {
                guard progress.position < end else {
                    if header.compressedSize != nil {
                        let result = try decompressor.decompress(
                            UnsafeRawBufferPointer(start: nil, count: 0), output: deliver)
                        guard result.finished else { throw ZIPError.corrupt("Deflate stream is truncated", path: name) }
                        progress.finished = true
                        break
                    }
                    return nil
                }
                let chunk = try reader.read(
                    progress.position, Int(min(65_536, end - progress.position)), "entry data")
                progress.inFlight = UInt64(chunk.count)
                let result = try chunk.withUnsafeBytes { try decompressor.decompress($0, output: deliver) }
                progress.inFlight = 0
                progress.position += UInt64(result.consumed)
                progress.finished = result.finished
                if !result.finished && result.consumed < chunk.count {
                    throw ZIPError.corrupt("Deflate stream made no progress", path: name)
                }
            }
            if let compressed = header.compressedSize, progress.position != header.dataOffset + compressed {
                throw ZIPError.corrupt("data after the end of the Deflate stream", path: name)
            }
        } else {
            let end = header.dataOffset + (header.compressedSize ?? 0)
            while progress.position < end {
                try Task.checkCancellation()
                let chunk = try reader.read(
                    progress.position, Int(min(65_536, end - progress.position)), "entry data")
                try chunk.withUnsafeBytes(deliver)
                progress.position += UInt64(chunk.count)
            }
        }

        let position = progress.position
        let compressed = position - header.dataOffset
        var next = position
        var sizes = (crc: header.crc32 ?? 0, compressed: header.compressedSize ?? 0, size: header.size ?? 0)
        if header.usesDescriptor {
            guard let descriptor = try Descriptor(reader, at: position, available: available, wide: header.zip64)
            else { return nil }
            sizes = (descriptor.crc, descriptor.compressed, descriptor.size)
            next = position + descriptor.length
            guard compressed == sizes.compressed else {
                throw ZIPError.corrupt("data descriptor does not match the entry", path: name, at: position)
            }
        }
        guard progress.produced == sizes.size else {
            throw ZIPError.corrupt("entry unpacks to a different size than declared", path: name)
        }
        guard progress.crc.value == sizes.crc else {
            throw ZIPError(.checksumMismatch, "CRC-32 does not match", path: name)
        }
        return next
    }
}

/// How far an entry is unpacked, kept between reads while its bytes arrive.
private final class Progress {
    let header: LocalHeader
    var sink: (any ZIPEntrySink)?
    let decompressor: (any ZIPDecompressor)?
    var crc = CRC32()
    var produced: UInt64 = 0
    var position: UInt64
    // Input handed to the decompressor but not yet counted in `position`.
    var inFlight: UInt64 = 0
    var finished = false

    init(_ header: LocalHeader, sink: (any ZIPEntrySink)?, profile: ZIPReadProfile) throws {
        self.header = header
        self.sink = sink
        position = header.dataOffset
        if header.method == .deflate, let inflater = profile.inflater {
            decompressor = try inflater()
        } else {
            decompressor = nil
        }
    }
}

/// A local header and what follows from it.
private final class LocalHeader {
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

    var knownEnd: UInt64? { compressedSize.map { dataOffset + $0 } }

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
        let allowedFlags: UInt16 = 0x0808 | (method == .deflate ? 0x0006 : 0)
        guard flags & ~allowedFlags == 0 else {
            throw ZIPError.unsupported(
                "general-purpose flags 0x\(String(flags, radix: 16))", path: lossyName, at: offset)
        }
        guard needed & 0xFF <= 45 else {
            throw ZIPError.unsupported("needs ZIP version \(needed & 0xFF)", path: lossyName, at: offset)
        }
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
            var replacement = FieldReader(field, at: offset)
            guard replacement.remaining >= 16 else {
                throw ZIPError.corrupt("ZIP64 field lacks a size", path: lossyName, at: offset)
            }
            sizes.size = try replacement.u64()
            sizes.compressed = try replacement.u64()
        }
        if usesDescriptor && method == .stored {
            throw ZIPError.unsupported(
                "stored entry with a data descriptor can't be read before the archive is complete", path: lossyName,
                at: offset)
        }

        name = try EntryPath.decode(rawName, utf8Flag: flags & 0x0800 != 0, unicodePath: fields.unicodePath, at: offset)
        let parts = try EntryPath.components(of: name, rule: profile.paths)
        let pathBytes = parts.reduce(max(parts.count - 1, 0)) { $0 + $1.utf8.count }
        guard pathBytes <= limits.maximumPathBytes, parts.count <= limits.maximumPathDepth else {
            throw ZIPError.limit("entry path is too long or too deep", path: name)
        }
        isDirectory = name.hasSuffix("/") || (profile.paths == .normalizing && name.hasSuffix("\\"))
        if parts.isEmpty, !isDirectory { throw ZIPError(.unsafePath, "unsafe entry name", path: name) }
        components = parts.isEmpty ? nil : parts
        // Sizes in the header count unless a descriptor replaces them; then they may be zero.
        let known = !usesDescriptor
        crc32 = known ? crc : nil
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
        entry =
            parts.isEmpty
            ? nil
            : ZIPLocalEntry(
                name: name, path: parts.joined(separator: "/"), isDirectory: isDirectory, method: method,
                modified: ZIPDOSDateTime(time: time, date: date), offset: offset, crc32: crc32,
                compressedSize: compressedSize, size: size)
    }
}

/// A data descriptor, with or without its signature, 4- or 8-byte sizes.
private struct Descriptor {
    let crc: UInt32
    let compressed: UInt64
    let size: UInt64
    let length: UInt64

    /// Reads the descriptor at `offset`, or `nil` when it isn't all there yet.
    init?(_ reader: BoundedReader, at offset: UInt64, available: UInt64, wide: Bool) throws {
        let longest: UInt64 = wide ? 24 : 16
        let present = available - min(available, offset)
        let bytes = try reader.read(offset, Int(min(present, longest)), "data descriptor")
        var head = FieldReader(bytes, at: offset)
        let first = bytes.count >= 4 ? try head.u32() : 0
        let signed = first == 0x0807_4b50
        let length = (signed ? 4 : 0) + (wide ? 20 : 12)
        guard bytes.count >= length else {
            // Without a signature a 12- or 20-byte descriptor needs no more than that.
            if present < longest { return nil }
            throw ZIPError.corrupt("truncated data descriptor", at: offset)
        }
        var fields = FieldReader(bytes, at: offset)
        if signed { try fields.skip(4) }
        crc = try fields.u32()
        if wide {
            compressed = try fields.u64()
            size = try fields.u64()
        } else {
            compressed = UInt64(try fields.u32())
            size = UInt64(try fields.u32())
        }
        self.length = UInt64(length)
    }
}
