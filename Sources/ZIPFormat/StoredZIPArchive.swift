import Foundation

/// A deterministic ZIP writer for generated packages such as EPUB, DOCX, ODT
/// and page-image archives.
///
/// Entries are stored without compression, in the given order, with fixed
/// timestamps, so equal input always gives equal bytes. This is the writer
/// that Swift-Markdown-Engine and MarkDocs ship as `StoredZIPArchive` and
/// `ExportPackageZIP`, with the same bytes and failures. It needs no zlib.
public enum StoredZIPArchive {
    /// Why an archive could not be written.
    public enum Failure: Error, Sendable, Hashable {
        /// An entry name is empty, too long, unsafe or repeated, or there are no entries.
        case invalidEntry(String)
        /// The archive would exceed the size limit or the format's limits.
        case tooLarge
    }

    /// The default size limit: 64 MiB.
    public static let defaultMaximumBytes = 64 * 1024 * 1024

    /// Writes entries into an archive with ``ZIPWriter/NameRule/generated`` names.
    ///
    /// - Parameters:
    ///   - entries: Names and contents, in archive order.
    ///   - maximumBytes: The largest archive accepted.
    /// - Throws: ``Failure``, or `CancellationError` if the task is cancelled.
    public static func encode(
        _ entries: [(name: String, data: Data)], maximumBytes: Int = defaultMaximumBytes
    ) throws -> Data {
        try encode(entries, names: .generated, maximumBytes: maximumBytes)
    }

    /// Writes entries into an archive with an explicit name and size profile.
    public static func encode(
        _ entries: [(name: String, data: Data)], names: ZIPWriter.NameRule, maximumBytes: Int
    ) throws -> Data {
        guard !entries.isEmpty, entries.count < 0xFFFF else { throw Failure.invalidEntry("") }
        let options = ZIPWriter.Options(
            names: names, timestamp: .epoch, attributes: .none, maximumBytes: maximumBytes, compressor: nil)
        do {
            return try ZIPWriter.write(entries.map { .file($0.name, $0.data) }, options: options)
        } catch let error as ZIPError {
            if error.kind == .invalidEntry { throw Failure.invalidEntry(error.path ?? "") }
            throw Failure.tooLarge
        }
    }
}
