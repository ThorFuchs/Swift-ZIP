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
    /// descriptor after the bytes carries them. A stored entry with a
    /// descriptor has sizes, but no CRC-32, when its local header names them.
    public let crc32: UInt32?
    public let compressedSize: UInt64?
    public let size: UInt64?
    /// The general-purpose flags of the local header, to compare with other records.
    public let flags: UInt16
    /// Whether a data descriptor follows the bytes.
    public let usesDataDescriptor: Bool
    /// Whether the local header has a ZIP64 field.
    public let usesZIP64: Bool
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
/// Stored entries with a data descriptor have no recognizable end unless
/// their local header names the size, and are refused without it; archives
/// written by a tool for streaming use Deflate for those.
///
/// When the source or the sinks are asynchronous, use ``ZIPAsyncGrowingReader``.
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
    public var profile: ZIPReadProfile { state.profile }
    /// Where the reader stands; it changes only after an entry was delivered.
    public var checkpoint: Checkpoint { state.checkpoint }
    private var state: GrowingState
    // An entry whose bytes ended before its end.
    private var open: (progress: Progress, sink: (any ZIPEntrySink)?)?

    /// A reader starting at `checkpoint`.
    ///
    /// - Throws: ``ZIPError`` when the checkpoint's paths break the profile.
    public init(profile: ZIPReadProfile = .stored, checkpoint: Checkpoint = .start) throws {
        state = try GrowingState(profile: profile, checkpoint: checkpoint)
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
            var sink: (any ZIPEntrySink)?
            if let open, open.progress.header.offset == offset {
                (progress, sink) = open
            } else {
                abandon()
                guard available >= offset, available - offset >= 4 else { return .needsMoreBytes(at: offset) }
                if try isCentralDirectory(reader.read(offset, 4, "signature"), at: offset) {
                    return .centralDirectory(at: offset)
                }
                guard let header = try LocalHeader(reader, at: offset, available: available, profile: profile) else {
                    return .needsMoreBytes(at: offset)
                }
                if let end = header.dataEnd, end > available { return .needsMoreBytes(at: offset) }
                try state.admit(header)
                sink = try header.entry.flatMap(makeSink)
                progress = try Progress(header, profile: profile)
            }
            let completed: EntryEnd?
            do {
                completed = try unpack(progress, into: &sink, reader: reader, available: available)
                if completed != nil {
                    open = nil
                    try sink?.finish()
                }
            } catch {
                open = nil
                sink?.abort()
                throw error
            }
            guard let completed else {
                open = (progress, sink)
                return .needsMoreBytes(at: offset)
            }
            state.commit(progress.header, completed)
        }
    }

    /// Aborts the entry that a read left open, if any; the next read starts
    /// it again from its local header.
    public func abandon() {
        open?.sink?.abort()
        open = nil
    }

    deinit { open?.sink?.abort() }

    /// Unpacks the entry's bytes, as far as they are there, into its sink and
    /// checks its descriptor.
    ///
    /// - Returns: What was read, or `nil` when the bytes end first.
    private func unpack(
        _ progress: Progress, into sink: inout (any ZIPEntrySink)?, reader: BoundedReader, available: UInt64
    ) throws -> EntryEnd? {
        while !progress.finished {
            try Task.checkCancellation()
            guard let length = progress.nextLength(available: available) else { return nil }
            let chunk = try reader.read(progress.position, length, "entry data")
            try state.unpack(chunk, of: progress) { try sink?.write($0) }
        }
        return try progress.complete(reader: reader, available: available)
    }
}
