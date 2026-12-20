import Foundation

/// Writes ZIP archives in memory.
///
/// Entries keep the given order, names are written in UTF-8 with the UTF-8
/// flag, and no extra fields are added, so a format whose first entry must
/// be a stored `mimetype` (EPUB, ODT) gets exactly that. Which entries a
/// format needs, and in which order, is the caller's rule. ZIP64 is not
/// written: an archive stays below 4 GiB and 65 535 entries.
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

        /// Creates options.
        public init(
            names: NameRule = .portable, timestamp: ZIPDOSDateTime? = .epoch, timeZone: TimeZone = .current,
            attributes: Attributes = .none, maximumBytes: Int = 64 << 20, compressor: (any ZIPCompressor)? = nil
        ) {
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
        guard entries.count < 0xFFFF else { throw ZIPError.limit("more than 65 534 entries need ZIP64") }
        try checkNames(entries, rule: options.names)

        struct Prepared {
            let name: Data
            let method: UInt16
            let payload: Data
            let crc: UInt32
            let size: Int
            let time: ZIPDOSDateTime
            let external: UInt32
        }
        var prepared: [Prepared] = []
        prepared.reserveCapacity(entries.count)
        var total = 22
        let now = Date()
        for entry in entries {
            try Task.checkCancellation()
            let name = Data((entry.isDirectory ? entry.name + "/" : entry.name).utf8)
            var method: UInt16 = 0
            var payload = entry.isDirectory ? Data() : entry.data
            if !entry.isDirectory, entry.method != .stored {
                guard let compressor = options.compressor else {
                    throw ZIPError(.invalidEntry, "Deflate needs a compressor", path: entry.name)
                }
                let compressed = try compressor.deflate(entry.data)
                if entry.method == .deflate || compressed.count < entry.data.count {
                    method = 8
                    payload = compressed
                }
            }
            guard payload.count < 0xFFFF_FFFF, entry.data.count < 0xFFFF_FFFF else {
                throw ZIPError.limit("entries of 4 GiB need ZIP64", path: entry.name)
            }
            let (sum, overflow) = total.addingReportingOverflow(76 + 2 * name.count + payload.count)
            guard !overflow, sum <= options.maximumBytes, sum < 0xFFFF_FFFF else {
                throw ZIPError.limit("archive would exceed \(options.maximumBytes) bytes")
            }
            total = sum
            let external: UInt32
            switch options.attributes {
            case .none: external = 0
            case .unix: external = entry.isDirectory ? (0o040755 << 16 | 0x10) : 0o100644 << 16
            }
            prepared.append(
                Prepared(
                    name: name, method: method, payload: payload,
                    crc: entry.isDirectory ? 0 : CRC32.checksum(entry.data),
                    size: entry.isDirectory ? 0 : entry.data.count,
                    time: options.timestamp ?? ZIPDOSDateTime(entry.modified ?? now, in: options.timeZone),
                    external: external))
        }

        let madeBy: UInt16 = options.attributes == .unix ? 3 << 8 | 20 : 20
        var output = Data()
        var central = Data()
        output.reserveCapacity(total)
        for item in prepared {
            try Task.checkCancellation()
            let offset = UInt32(output.count)
            output.appendLE(UInt32(0x0403_4b50))
            output.appendLE(UInt16(20))
            output.appendLE(UInt16(0x0800))
            output.appendLE(item.method)
            output.appendLE(item.time.time)
            output.appendLE(item.time.date)
            output.appendLE(item.crc)
            output.appendLE(UInt32(item.payload.count))
            output.appendLE(UInt32(item.size))
            output.appendLE(UInt16(item.name.count))
            output.appendLE(UInt16(0))
            output.append(item.name)
            output.append(item.payload)

            central.appendLE(UInt32(0x0201_4b50))
            central.appendLE(madeBy)
            central.appendLE(UInt16(20))
            central.appendLE(UInt16(0x0800))
            central.appendLE(item.method)
            central.appendLE(item.time.time)
            central.appendLE(item.time.date)
            central.appendLE(item.crc)
            central.appendLE(UInt32(item.payload.count))
            central.appendLE(UInt32(item.size))
            central.appendLE(UInt16(item.name.count))
            central.appendLE(UInt16(0))  // extra
            central.appendLE(UInt16(0))  // comment
            central.appendLE(UInt16(0))  // disk
            central.appendLE(UInt16(0))  // internal attributes
            central.appendLE(item.external)
            central.appendLE(offset)
            central.append(item.name)
        }
        let directoryOffset = UInt32(output.count)
        output.append(central)
        output.appendLE(UInt32(0x0605_4b50))
        output.appendLE(UInt16(0))
        output.appendLE(UInt16(0))
        output.appendLE(UInt16(prepared.count))
        output.appendLE(UInt16(prepared.count))
        output.appendLE(UInt32(central.count))
        output.appendLE(directoryOffset)
        output.appendLE(UInt16(0))
        return output
    }

    static func checkNames(_ entries: [Entry], rule: NameRule) throws {
        switch rule {
        case .generated:
            var seen = Set<String>()
            for entry in entries {
                guard isGenerated(entry.name), seen.insert(entry.name.lowercased()).inserted else {
                    throw ZIPError(.invalidEntry, "name is not a generated name or repeats", path: entry.name)
                }
            }
        case .portable:
            var paths = PathIndex(rule: .foldingCaseAndUnicode)
            for entry in entries {
                let invalid = ZIPError(.invalidEntry, "name is not a portable path", path: entry.name)
                guard entry.name.utf8.count < 0xFFFF, !entry.name.hasSuffix("/"),
                    let components = try? EntryPath.components(of: entry.name, rule: .portable)
                else { throw invalid }
                do {
                    try paths.insert(components, isDirectory: entry.isDirectory, name: entry.name)
                } catch {
                    throw ZIPError(.invalidEntry, "name collides with another entry", path: entry.name)
                }
            }
        case .unchecked:
            for entry in entries where entry.name.utf8.count >= 0xFFFF {
                throw ZIPError(.invalidEntry, "name is longer than 65 534 bytes", path: entry.name)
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
