/// Why an archive could not be read or written.
///
/// Every failure names its ``Kind`` so a caller can tell damaged input from an
/// unsupported feature or a limit of its profile, plus a short English detail.
/// ``path`` is the entry's name as stored in the archive, when the failure
/// belongs to one entry, and ``offset`` the archive offset of the structure
/// that failed, when there is one.
public struct ZIPError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The kind of failure.
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        /// The data is not a ZIP archive, or it is damaged or contradictory.
        case corrupt
        /// The archive uses a feature outside the profile: ZIP64, encryption,
        /// a multi-part archive or another compression method.
        case unsupported
        /// An entry name is absolute, leaves the archive or contains
        /// characters the profile forbids.
        case unsafePath
        /// Two entries would land on the same path, or a file would sit where
        /// a folder is.
        case collision
        /// The archive is larger than the profile's ``ZIPLimits`` allow.
        case limitExceeded
        /// An entry's contents don't match its CRC-32.
        case checksumMismatch
        /// An entry handed to a writer is not acceptable.
        case invalidEntry
        /// Reading the underlying bytes failed.
        case io
    }

    /// The kind of failure.
    public let kind: Kind
    /// A short English explanation.
    public let detail: String
    /// The entry's name as stored, if the failure belongs to one entry.
    public let path: String?
    /// The archive offset of the failing structure, if known.
    public let offset: UInt64?

    /// Creates an error.
    public init(_ kind: Kind, _ detail: String, path: String? = nil, offset: UInt64? = nil) {
        self.kind = kind
        self.detail = detail
        self.path = path
        self.offset = offset
    }

    public var description: String {
        var text = "\(kind.rawValue): \(detail)"
        if let path { text += " (\(path))" }
        if let offset { text += " at offset \(offset)" }
        return text
    }
}

extension ZIPError {
    static func corrupt(_ detail: String, path: String? = nil, at offset: UInt64? = nil) -> ZIPError {
        ZIPError(.corrupt, detail, path: path, offset: offset)
    }

    static func unsupported(_ detail: String, path: String? = nil, at offset: UInt64? = nil) -> ZIPError {
        ZIPError(.unsupported, detail, path: path, offset: offset)
    }

    static func limit(_ detail: String, path: String? = nil) -> ZIPError {
        ZIPError(.limitExceeded, detail, path: path)
    }
}

/// Adds two archive quantities, failing instead of overflowing.
func checkedSum(_ a: UInt64, _ b: UInt64, at offset: UInt64? = nil) throws -> UInt64 {
    let (value, overflow) = a.addingReportingOverflow(b)
    guard !overflow else { throw ZIPError.corrupt("size or offset overflow", at: offset) }
    return value
}
