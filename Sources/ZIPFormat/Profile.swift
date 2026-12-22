import Foundation

/// Bounds applied before anything is allocated or unpacked, against archives
/// that unpack to far more than they look like (zip bombs).
///
/// All sizes come from the central directory, which is checked against each
/// local header. Unpacking stops as soon as an entry produces more bytes
/// than it declared, so the limits hold for the bytes actually produced.
public struct ZIPLimits: Sendable, Hashable {
    /// Maximum number of entries.
    public var maximumEntries: Int
    /// Maximum unpacked bytes of one entry.
    public var maximumEntryBytes: UInt64
    /// Maximum unpacked bytes of all entries together.
    public var maximumTotalBytes: UInt64
    /// Maximum ratio of unpacked to packed bytes of one entry, checked for
    /// entries larger than ``ratioThreshold``.
    public var maximumRatio: UInt64
    /// Entries up to this many unpacked bytes skip the ratio check.
    public var ratioThreshold: UInt64
    /// Maximum UTF-8 bytes of one entry path.
    public var maximumPathBytes: Int
    /// Maximum number of components of one entry path.
    public var maximumPathDepth: Int

    /// Creates limits.
    public init(
        maximumEntries: Int, maximumEntryBytes: UInt64, maximumTotalBytes: UInt64, maximumRatio: UInt64,
        ratioThreshold: UInt64 = 1 << 20, maximumPathBytes: Int = 4096, maximumPathDepth: Int = 64
    ) {
        self.maximumEntries = maximumEntries
        self.maximumEntryBytes = maximumEntryBytes
        self.maximumTotalBytes = maximumTotalBytes
        self.maximumRatio = maximumRatio
        self.ratioThreshold = ratioThreshold
        self.maximumPathBytes = maximumPathBytes
        self.maximumPathDepth = maximumPathDepth
    }

    /// 10 000 entries, 1 GiB in all and a ratio of 200: generous for any
    /// document project.
    public static let documents = ZIPLimits(
        maximumEntries: 10_000, maximumEntryBytes: 1 << 30, maximumTotalBytes: 1 << 30, maximumRatio: 200)

    /// For large exports unpacked entry by entry: every entry the format
    /// allows without ZIP64, up to 64 GiB unpacked in all, a ratio of 1 000.
    public static let largeArchives = ZIPLimits(
        maximumEntries: 65_535, maximumEntryBytes: UInt64(UInt32.max - 1), maximumTotalBytes: 64 << 30,
        maximumRatio: 1_000)

    /// For ZIP64 archives unpacked entry by entry: a million entries, 1 TiB
    /// per entry, 4 TiB in all, a ratio of 1 000.
    public static let zip64Archives = ZIPLimits(
        maximumEntries: 1_000_000, maximumEntryBytes: 1 << 40, maximumTotalBytes: 4 << 40, maximumRatio: 1_000)
}

/// Turns compressed entry data back into its bytes, one stream per entry.
///
/// ZIPFormat has no compression of its own; ZIPDeflate supplies zlib's
/// raw Deflate. An instance is used for exactly one entry.
public protocol ZIPDecompressor: AnyObject {
    /// Unpacks some of `input` and hands each piece of output to `output`
    /// before producing more.
    ///
    /// - Returns: How many input bytes were used, and whether the stream
    ///   ended. A stream must not use input past its end.
    func decompress(
        _ input: UnsafeRawBufferPointer, output: (UnsafeRawBufferPointer) throws -> Void
    ) throws -> (consumed: Int, finished: Bool)
}

/// Compresses one entry's bytes as raw Deflate for a ``ZIPWriter``.
public protocol ZIPCompressor: Sendable {
    /// The raw Deflate stream for `data`.
    func deflate(_ data: Data) throws -> Data

    /// A stream that compresses one entry in pieces, for
    /// ``ZIPStreamWriter/addFile(_:from:method:modified:)``; `nil` when the
    /// compressor works only on whole entries.
    func makeStream() throws -> (any ZIPCompressionStream)?
}

extension ZIPCompressor {
    /// Whole entries only.
    public func makeStream() throws -> (any ZIPCompressionStream)? { nil }
}

/// What a reader accepts: paths, collisions, limits and compression methods.
///
/// The default profiles refuse ZIP64; ``zip64`` enables reading it. Every
/// profile refuses encryption, multi-part archives and every compression
/// method but Store and Deflate.
public struct ZIPReadProfile: Sendable {
    /// Which entry names are acceptable.
    public var paths: ZIPPathRule
    /// Which paths count as the same.
    public var collisions: ZIPCollisionRule
    /// How names without a UTF-8 flag are decoded.
    public var legacyNames: ZIPLegacyNameRule = .detectUTF8
    /// Size bounds.
    public var limits: ZIPLimits
    /// Makes a decompressor for each Deflate entry; `nil` refuses Deflate.
    public var inflater: (@Sendable () throws -> any ZIPDecompressor)?
    /// Whether ZIP64 records, extra fields and data descriptors are read:
    /// archives and entries of 4 GiB and more, 65 535 entries and more.
    public var zip64: Bool

    /// Creates a profile.
    public init(
        paths: ZIPPathRule = .portable, collisions: ZIPCollisionRule = .foldingCaseAndUnicode,
        limits: ZIPLimits = .documents, inflater: (@Sendable () throws -> any ZIPDecompressor)? = nil,
        zip64: Bool = false
    ) {
        self.paths = paths
        self.collisions = collisions
        self.limits = limits
        self.inflater = inflater
        self.zip64 = zip64
    }

    /// Stored entries only, strict names: checks archives that a
    /// deterministic writer produced, without zlib.
    public static var stored: ZIPReadProfile { ZIPReadProfile() }
}
