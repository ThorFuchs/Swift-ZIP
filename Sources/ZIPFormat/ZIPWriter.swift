import Foundation

/// Writes ZIP archives in memory.
///
/// Entries keep the given order, names are written in UTF-8 with the UTF-8
/// flag, and no extra fields are added, so a format whose first entry must
/// be a stored `mimetype` (EPUB, ODT) gets exactly that. Which entries a
/// format needs, and in which order, is the caller's rule. By default ZIP64
/// is not written: an archive stays below 4 GiB and 65 535 entries. With
/// ``Options/zip64`` set to ``ZIP64/whenNeeded`` larger archives get ZIP64
/// records. ``ZIPStreamWriter`` writes the same bytes without holding the
/// archive in memory.
///
/// With ``Options/deterministic`` equal entries always give equal bytes:
/// stored entries, a fixed 1980 timestamp and no host attributes.
public enum ZIPWriter {
    /// How an entry's bytes are stored.
    public enum Method: Sendable, Hashable {
        /// Uncompressed.
        case stored
        /// Deflate, even when that doesn't make the entry smaller.
        case deflate
        /// Deflate when that makes the entry smaller, else stored.
        case smallest
    }

    /// Which entry names a writer accepts.
    public enum NameRule: Sendable, Hashable {
        /// Names a program generates: ASCII letters, digits, `-`, `.`, `_`,
        /// `[`, `]` and `/` between non-empty components other than `.` and
        /// `..`, at most 255 bytes, unique regardless of letter case.
        case generated
        /// Any relative path that ``ZIPPathRule/portable`` reads back, with no
        /// two paths that differ only in case or Unicode normalization and no
        /// file where a folder is.
        case portable
        /// Names as given, only limited to 65 535 bytes. For tests and for
        /// callers that checked names themselves.
        case unchecked
    }

    /// One file or folder to write.
    public struct Entry: Sendable, Hashable {
        /// The path inside the archive, without a trailing `/`.
        public var name: String
        /// Whether the entry is a folder.
        public var isDirectory: Bool
        /// The contents; empty for a folder.
        public var data: Data
        /// How the contents are stored.
        public var method: Method
        /// The modification time, used when ``Options/timestamp`` is `nil`.
        public var modified: Date?

        /// Creates an entry.
        public init(
            name: String, isDirectory: Bool = false, data: Data = Data(), method: Method = .stored,
            modified: Date? = nil
        ) {
            self.name = name
            self.isDirectory = isDirectory
            self.data = data
            self.method = method
            self.modified = modified
        }

        /// A file entry.
        public static func file(_ name: String, _ data: Data, method: Method = .stored, modified: Date? = nil) -> Entry
        {
            Entry(name: name, data: data, method: method, modified: modified)
        }

        /// A folder entry.
        public static func directory(_ name: String, modified: Date? = nil) -> Entry {
            Entry(name: name, isDirectory: true, modified: modified)
        }
    }

    /// Host attributes written to the central directory.
    public enum Attributes: Sendable, Hashable {
        /// None: version made by MS-DOS 2.0, external attributes zero.
        case none
        /// Unix modes 644 for files and 755 for folders.
        case unix
    }

    /// How archives are written.
    public struct Options: Sendable {
        /// Which names are accepted.
        public var names: NameRule
        /// The time of every entry, or `nil` to use each entry's
        /// ``Entry/modified`` date, else the current time.
        public var timestamp: ZIPDOSDateTime?
        /// The time zone for entry dates when ``timestamp`` is `nil`.
        public var timeZone: TimeZone
        /// Host attributes.
        public var attributes: Attributes
        /// The largest archive accepted.
        public var maximumBytes: Int
        /// Compresses Deflate entries; `nil` refuses them. ZIPDeflate supplies zlib.
        public var compressor: (any ZIPCompressor)?
        /// When ZIP64 records are written.
        public var zip64: ZIP64

        /// Creates options.
        public init(
            names: NameRule = .portable, timestamp: ZIPDOSDateTime? = .epoch, timeZone: TimeZone = .current,
            attributes: Attributes = .none, maximumBytes: Int = 64 << 20, compressor: (any ZIPCompressor)? = nil,
            zip64: ZIP64 = .never
        ) {
            self.zip64 = zip64
            self.names = names
            self.timestamp = timestamp
            self.timeZone = timeZone
            self.attributes = attributes
            self.maximumBytes = maximumBytes
            self.compressor = compressor
        }

        /// Stored entries, portable names, 1 January 1980, no attributes:
        /// equal input gives equal bytes on every platform.
        public static var deterministic: Options { Options() }
    }

    /// Writes `entries` as a ZIP archive.
    ///
    /// - Throws: ``ZIPError`` with kind ``ZIPError/Kind/invalidEntry`` for a
    ///   name the rule refuses or a Deflate entry without a compressor, and
    ///   ``ZIPError/Kind/limitExceeded`` when the archive would be too large;
    ///   `CancellationError` when the task is cancelled.
    public static func write(_ entries: [Entry], options: Options = .deterministic) throws -> Data {
        guard entries.count < 0xFFFF || options.zip64 == .whenNeeded else {
            throw ZIPError.limit("more than 65 534 entries need ZIP64")
        }
        var names = NameChecker(options.names)
        for entry in entries { try names.check(entry.name, isDirectory: entry.isDirectory) }
        let output = ZIPDataOutput()
        let writer = ZIPStreamWriter(to: output, options: options, checkingNames: false)
        for entry in entries { try writer.add(entry) }
        try writer.finish()
        return output.data
    }

    /// Checks names one at a time against the rule and all earlier names.
    struct NameChecker {
        private let rule: NameRule
        private var seen = Set<String>()
        private var paths = PathIndex(rule: .foldingCaseAndUnicode)

        init(_ rule: NameRule) { self.rule = rule }

        mutating func check(_ name: String, isDirectory: Bool) throws {
            switch rule {
            case .generated:
                guard isGenerated(name), seen.insert(name.lowercased()).inserted else {
                    throw ZIPError(.invalidEntry, "name is not a generated name or repeats", path: name)
                }
            case .portable:
                let invalid = ZIPError(.invalidEntry, "name is not a portable path", path: name)
                guard name.utf8.count < 0xFFFF, !name.hasSuffix("/"),
                    let components = try? EntryPath.components(of: name, rule: .portable)
                else { throw invalid }
                do {
                    try paths.insert(components, isDirectory: isDirectory, name: name)
                } catch {
                    throw ZIPError(.invalidEntry, "name collides with another entry", path: name)
                }
            case .unchecked:
                guard name.utf8.count < 0xFFFF else {
                    throw ZIPError(.invalidEntry, "name is longer than 65 534 bytes", path: name)
                }
            }
        }
    }

    /// Whether `name` follows ``NameRule/generated``.
    public static func isGenerated(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255 else { return false }
        let allowed = name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
                UInt8(ascii: "/"), UInt8(ascii: "["), UInt8(ascii: "]"):
                true
            default: false
            }
        }
        let components = name.split(separator: "/", omittingEmptySubsequences: false)
        return allowed && components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
