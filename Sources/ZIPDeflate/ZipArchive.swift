import Foundation
import ZIPFormat

/// Reads and writes ZIP archives in memory, with the API that Swift-DocStudio's
/// `ProjectArchive` module offered.
///
/// Entries are stored or compressed with Deflate, the two methods every ZIP
/// tool writes. ZIP64, encryption, multi-disk archives and other compression
/// methods are rejected with ``ZipArchive/Error``. Reading checks every
/// path, size and CRC, so an archive from anywhere can be read safely: see
/// ``ZipArchive/Limits``.
///
/// ```swift
/// let data = try ZipArchive.write([.file("main.typ", Data("= Hello".utf8))])
/// let entries = try ZipArchive.read(data)
/// ```
///
/// For archives that don't fit in memory, use ``ZIPReader`` with a
/// ``ZIPFileSource`` and unpack entry by entry.
public enum ZipArchive {
    /// One file or folder in an archive.
    public struct Entry: Sendable, Hashable {
        /// The path inside the archive, such as `chapters/intro.typ`, with
        /// `/` between components and no trailing `/`.
        public var path: String
        /// Whether the entry is a folder.
        public var isDirectory: Bool
        /// The file contents; empty for a folder.
        public var data: Data
        /// When the entry was last modified, to the nearest two seconds.
        public var modified: Date?

        /// Creates an entry.
        public init(path: String, isDirectory: Bool = false, data: Data = Data(), modified: Date? = nil) {
            self.path = path
            self.isDirectory = isDirectory
            self.data = data
            self.modified = modified
        }

        /// A file entry.
        public static func file(_ path: String, _ data: Data, modified: Date? = nil) -> Entry {
            Entry(path: path, data: data, modified: modified)
        }

        /// A folder entry.
        public static func directory(_ path: String, modified: Date? = nil) -> Entry {
            Entry(path: path, isDirectory: true, modified: modified)
        }
    }

    /// Bounds applied while reading, against archives that unpack to far
    /// more than they look like (zip bombs).
    public struct Limits: Sendable, Hashable {
        /// Maximum number of entries.
        public var maximumEntries: Int
        /// Maximum unpacked bytes of all entries together.
        public var maximumBytes: Int
        /// Maximum ratio of unpacked to packed bytes of one entry, checked
        /// for entries over 1 MiB.
        public var maximumRatio: Int

        /// 10 000 entries, 1 GiB and a ratio of 200: generous for any
        /// document project.
        public static let `default` = Limits(maximumEntries: 10_000, maximumBytes: 1 << 30, maximumRatio: 200)

        /// Creates limits.
        public init(maximumEntries: Int, maximumBytes: Int, maximumRatio: Int) {
            self.maximumEntries = maximumEntries
            self.maximumBytes = maximumBytes
            self.maximumRatio = maximumRatio
        }

        var zipLimits: ZIPLimits {
            let bytes = UInt64(max(maximumBytes, 0))
            return ZIPLimits(
                maximumEntries: maximumEntries, maximumEntryBytes: bytes, maximumTotalBytes: bytes,
                maximumRatio: UInt64(max(maximumRatio, 0)))
        }
    }

    /// Why an archive couldn't be read or written.
    public enum Error: Swift.Error, Sendable, Equatable, CustomStringConvertible {
        /// The data isn't a ZIP archive, or it is damaged.
        case corrupt(String)
        /// The archive uses a feature this reader doesn't support, such as
        /// ZIP64, encryption or another compression method.
        case unsupported(String)
        /// An entry has a path that is absolute or leaves the archive, such
        /// as `../secret`, or that collides with another entry.
        case unsafePath(String)
        /// The archive is larger than ``Limits`` allow.
        case tooLarge(String)
        /// An entry's contents don't match its checksum.
        case checksumMismatch(String)

        public var description: String {
            switch self {
            case .corrupt(let detail): "The archive is damaged: \(detail)"
            case .unsupported(let detail): "The archive uses an unsupported feature: \(detail)"
            case .unsafePath(let path): "The archive contains an unsafe path: \(path)"
            case .tooLarge(let detail): "The archive is too large: \(detail)"
            case .checksumMismatch(let path): "The archive entry \(path) is damaged."
            }
        }

        /// The facade's error for a ``ZIPError`` of a ``ZIPReader`` or ``ZIPWriter``.
        public init(_ error: ZIPError) {
            let detail = error.path.map { "\(error.detail): \($0)" } ?? error.detail
            switch error.kind {
            case .corrupt, .io: self = .corrupt(detail)
            case .unsupported: self = .unsupported(detail)
            case .unsafePath, .collision: self = .unsafePath(error.path ?? error.detail)
            case .limitExceeded: self = .tooLarge(detail)
            case .checksumMismatch: self = .checksumMismatch(error.path ?? "")
            case .invalidEntry: self = .unsupported(detail)
            }
        }
    }

    /// The read profile behind ``read(_:limits:)``: Store and Deflate,
    /// normalized names, collisions regardless of case and Unicode form.
    public static func profile(limits: Limits = .default) -> ZIPReadProfile {
        ZIPReadProfile(
            paths: .normalizing, collisions: .foldingCaseAndUnicode, limits: limits.zipLimits,
            inflater: { try ZlibInflater() })
    }

    // MARK: Writing

    /// Writes `entries` as a ZIP archive. Files are compressed with Deflate
    /// unless that doesn't make them smaller.
    ///
    /// Paths are written as given, in UTF-8; folders get a trailing `/`.
    /// Entries without a date get the current time.
    public static func write(_ entries: [Entry]) throws -> Data {
        let options = ZIPWriter.Options(
            names: .unchecked, timestamp: nil, attributes: .unix, maximumBytes: Int(UInt32.max - 1),
            compressor: ZlibDeflater())
        do {
            return try ZIPWriter.write(
                entries.map {
                    ZIPWriter.Entry(
                        name: $0.path, isDirectory: $0.isDirectory, data: $0.data, method: .smallest,
                        modified: $0.modified)
                }, options: options)
        } catch let error as ZIPError {
            throw Error(error)
        }
    }

    // MARK: Reading

    /// Reads every entry of a ZIP archive.
    ///
    /// Paths are normalized: `\` becomes `/`, a leading `./` and empty
    /// components are dropped, and folders lose their trailing `/`. Paths
    /// that are absolute, contain `..` or collide with another entry throw
    /// ``Error/unsafePath(_:)``; symbolic links are skipped.
    public static func read(_ data: Data, limits: Limits = .default) throws -> [Entry] {
        do {
            let reader = try ZIPReader(data: data, profile: profile(limits: limits))
            return try reader.entries.compactMap { entry in
                switch entry.kind {
                case .symbolicLink: return nil
                case .directory: return .directory(entry.path, modified: entry.modified.date())
                case .file: return .file(entry.path, try reader.data(for: entry), modified: entry.modified.date())
                }
            }
        } catch let error as ZIPError {
            throw Error(error)
        }
    }

    /// Normalizes an entry name to a relative path, or `nil` for the root.
    ///
    /// - Throws: ``Error/unsafePath(_:)`` for absolute paths, drive letters,
    ///   `..` and control characters.
    public static func normalize(_ name: String) throws -> String? {
        do {
            let components = try ZIPPathRule.normalizing.components(of: name)
            return components.isEmpty ? nil : components.joined(separator: "/")
        } catch let error as ZIPError {
            throw Error(error)
        }
    }
}
