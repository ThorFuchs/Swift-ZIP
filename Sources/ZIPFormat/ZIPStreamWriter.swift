import Foundation

/// Where a ``ZIPStreamWriter`` puts the archive's bytes, in order.
///
/// An output only appends. Creating, protecting and placing a file is the
/// caller's job: hand in a handle that is already open.
public protocol ZIPOutput: AnyObject {
    /// Appends `bytes`.
    func write(_ bytes: Data) throws
}

/// Collects an archive in memory.
public final class ZIPDataOutput: ZIPOutput {
    /// The bytes written so far.
    public private(set) var data = Data()

    /// Starts empty.
    public init() {}

    public func write(_ bytes: Data) throws { data.append(bytes) }
}

/// Appends an archive to an open file handle.
///
/// The handle is neither opened, closed, synchronized nor moved into place
/// here, so the caller keeps control of where and how the file appears.
public final class ZIPFileOutput: ZIPOutput {
    private let handle: FileHandle

    /// Writes to `handle` at its current offset.
    public init(_ handle: FileHandle) { self.handle = handle }

    public func write(_ bytes: Data) throws {
        do {
            try handle.write(contentsOf: bytes)
        } catch {
            throw ZIPError(.io, "write failed: \(error.localizedDescription)")
        }
    }
}

/// Compresses one entry as raw Deflate in pieces, for a ``ZIPStreamWriter``.
public protocol ZIPCompressionStream: AnyObject {
    /// Compresses `input` and hands each piece of output to `output`. With
    /// `finish` the stream ends after `input`; it isn't called again.
    func compress(_ input: Data, finish: Bool, output: (Data) throws -> Void) throws
}

extension ZIPWriter {
    /// When a writer uses ZIP64.
    public enum ZIP64: Sendable, Hashable {
        /// Never: an archive stays below 4 GiB and 65 535 entries, and a
        /// writer refuses anything larger. Every reader handles these.
        case never
        /// Only for the entries and the archive that need it: entries of
        /// 4 GiB and more, entries past 4 GiB, and 65 535 entries or more.
        /// Smaller archives stay byte-for-byte as with ``never``.
        case whenNeeded
    }
}

/// Writes a ZIP archive entry by entry to a ``ZIPOutput``, so neither the
/// entries nor the archive have to fit in memory.
///
/// ```swift
/// let writer = ZIPStreamWriter(to: ZIPFileOutput(handle), options: options)
/// try writer.add(.file("mimetype", Data("application/epub+zip".utf8)))
/// try writer.addFile("media/video.mp4", from: ZIPFileSource(url: video))
/// try writer.finish()
/// ```
///
/// ``add(_:)`` writes an entry whose bytes are at hand exactly as
/// ``ZIPWriter/write(_:options:)`` does. ``addFile(_:from:method:modified:)``
/// reads a source in pieces and puts the checksum and sizes in a data
/// descriptor after the bytes. With ``ZIPWriter/ZIP64/whenNeeded`` the
/// writer adds ZIP64 records where sizes, offsets or the entry count need
/// them. Names are checked one entry at a time against all earlier ones.
///
/// After any error the writer refuses further calls and the output holds an
/// incomplete archive, which the caller discards.
public final class ZIPStreamWriter {
    private let output: any ZIPOutput
    private let options: ZIPWriter.Options
    private var names: ZIPWriter.NameChecker?
    private let now = Date()
    private var buffer = Data()
    private var position: UInt64 = 0
    private var central = Data()
    private var count: UInt64 = 0
    // Archive bytes so far, counted as ZIPWriter does for its size limit.
    private var projected: UInt64 = 22
    private var state = State.open

    private enum State { case open, finished, failed }

    private static let small: UInt64 = 0xFFFF_FFFF
    // Streamed entries this large get a ZIP64 local header, because Deflate
    // may grow them past 4 GiB before their size is known.
    private static let streamThreshold: UInt64 = 0xF000_0000
    private static let chunk = 65_536

    /// A writer that appends to `output`.
    public init(to output: any ZIPOutput, options: ZIPWriter.Options = .deterministic) {
        self.output = output
        self.options = options
        self.names = ZIPWriter.NameChecker(options.names)
    }

    init(to output: any ZIPOutput, options: ZIPWriter.Options, checkingNames: Bool) {
        self.output = output
        self.options = options
        self.names = checkingNames ? ZIPWriter.NameChecker(options.names) : nil
    }

    /// The number of bytes written to the output so far.
    public var bytesWritten: UInt64 { position }

    /// Writes an entry whose bytes are in memory.
    ///
    /// - Throws: ``ZIPError`` for a refused name, a Deflate entry without a
    ///   compressor, or an archive that grows past its limits;
    ///   `CancellationError` when the task is cancelled.
    public func add(_ entry: ZIPWriter.Entry) throws {
        try run {
            try Task.checkCancellation()
            try checkCount()
            try names?.check(entry.name, isDirectory: entry.isDirectory)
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
            let size = UInt64(entry.isDirectory ? 0 : entry.data.count)
            let compressed = UInt64(payload.count)
            let wide = compressed >= Self.small || size >= Self.small
            if wide && options.zip64 == .never {
                throw ZIPError.limit("entries of 4 GiB need ZIP64", path: entry.name)
            }
            let record = Record(
                name: name, method: method, flags: 0x0800, time: time(entry.modified),
                crc: entry.isDirectory ? 0 : CRC32.checksum(entry.data), compressed: compressed, size: size,
                external: external(directory: entry.isDirectory), offset: position + UInt64(buffer.count),
                localZip64: wide)
            try reserve(record, path: entry.name)

            emit(record.localHeader())
            emit(payload)
            central.append(record.centralHeader(attributes: options.attributes))
            count += 1
            try flush(ifAbove: Self.chunk)
        }
    }

    /// Writes a file entry whose bytes are read from `source` in pieces.
    ///
    /// The source's size is taken when the call starts and must not change
    /// while it runs. A Deflate entry needs a compressor that can stream;
    /// ``ZIPWriter/Method/smallest`` compresses like
    /// ``ZIPWriter/Method/deflate`` here, since the stored bytes can't be
    /// kept for a comparison.
    ///
    /// - Throws: ``ZIPError`` for a refused name, a missing compressor, a
    ///   source that ends early, or an archive that grows past its limits;
    ///   `CancellationError` when the task is cancelled.
    public func addFile(
        _ name: String, from source: any ZIPByteSource, method: ZIPWriter.Method = .stored, modified: Date? = nil
    ) throws {
        try run {
            try Task.checkCancellation()
            try checkCount()
            try names?.check(name, isDirectory: false)
            let size = source.count
            var stream: (any ZIPCompressionStream)?
            if method != .stored {
                guard let made = try options.compressor?.makeStream() else {
                    throw ZIPError(.invalidEntry, "Deflate needs a streaming compressor", path: name)
                }
                stream = made
            }
            if size >= Self.small && options.zip64 == .never {
                throw ZIPError.limit("entries of 4 GiB need ZIP64", path: name)
            }
            var record = Record(
                name: Data(name.utf8), method: stream == nil ? 0 : 8, flags: 0x0808, time: time(modified),
                crc: 0, compressed: 0, size: 0, external: external(directory: false),
                offset: position + UInt64(buffer.count),
                localZip64: options.zip64 == .whenNeeded && size >= Self.streamThreshold)
            // Checked against the stored size first and again with the real one.
            var estimate = record
            estimate.compressed = size
            estimate.size = size
            try reserve(estimate, path: name, commit: false)

            emit(record.localHeader())
            var crc = CRC32()
            var compressed: UInt64 = 0
            let write = { (piece: Data) in
                compressed += UInt64(piece.count)
                self.emit(piece)
                try self.flush(ifAbove: Self.chunk)
            }
            var offset: UInt64 = 0
            while offset < size {
                try Task.checkCancellation()
                let piece = try source.read(at: offset, length: Int(min(UInt64(Self.chunk), size - offset)))
                guard !piece.isEmpty else {
                    throw ZIPError(.io, "source ended before its \(size) bytes", path: name, offset: offset)
                }
                offset += UInt64(piece.count)
                crc.update(piece)
                if let stream {
                    try stream.compress(piece, finish: offset == size, output: write)
                } else {
                    try write(piece)
                }
            }
            if let stream, size == 0 { try stream.compress(Data(), finish: true, output: write) }

            record.crc = crc.value
            record.compressed = compressed
            record.size = size
            if !record.localZip64 && compressed >= Self.small {
                throw ZIPError.limit("compressed entry reached 4 GiB without ZIP64", path: name)
            }
            try reserve(record, path: name)
            emit(record.descriptor())
            central.append(record.centralHeader(attributes: options.attributes))
            count += 1
            try flush(ifAbove: Self.chunk)
        }
    }

    /// Writes the central directory and end records.
    ///
    /// - Returns: The archive's size in bytes.
    @discardableResult
    public func finish() throws -> UInt64 {
        try run {
            let directoryOffset = position + UInt64(buffer.count)
            let directorySize = UInt64(central.count)
            let wide = count >= 0xFFFF || directoryOffset >= Self.small || directorySize >= Self.small
            if wide {
                guard options.zip64 == .whenNeeded else { throw ZIPError.limit("archive needs ZIP64") }
                projected += 76
                guard projected <= UInt64(max(options.maximumBytes, 0)) else {
                    throw ZIPError.limit("archive would exceed \(options.maximumBytes) bytes")
                }
            }
            emit(central)
            central = Data()
            if wide {
                let recordOffset = position + UInt64(buffer.count)
                var end = Data()
                end.appendLE(UInt32(0x0606_4b50))
                end.appendLE(UInt64(44))
                end.appendLE(options.attributes == .unix ? UInt16(3 << 8 | 45) : 45)
                end.appendLE(UInt16(45))
                end.appendLE(UInt32(0))
                end.appendLE(UInt32(0))
                end.appendLE(count)
                end.appendLE(count)
                end.appendLE(directorySize)
                end.appendLE(directoryOffset)
                end.appendLE(UInt32(0x0706_4b50))
                end.appendLE(UInt32(0))
                end.appendLE(recordOffset)
                end.appendLE(UInt32(1))
                emit(end)
            }
            let entries = UInt16(min(count, 0xFFFF))
            var end = Data()
            end.appendLE(UInt32(0x0605_4b50))
            end.appendLE(UInt16(0))
            end.appendLE(UInt16(0))
            end.appendLE(entries)
            end.appendLE(entries)
            end.appendLE(UInt32(min(directorySize, Self.small)))
            end.appendLE(UInt32(min(directoryOffset, Self.small)))
            end.appendLE(UInt16(0))
            emit(end)
            try flush(ifAbove: 0)
            state = .finished
            return position
        }
    }

    // MARK: - Internals

    private func run<T>(_ body: () throws -> T) throws -> T {
        guard state == .open else {
            throw ZIPError(.invalidEntry, state == .finished ? "archive is finished" : "an earlier write failed")
        }
        do {
            return try body()
        } catch {
            state = .failed
            throw error
        }
    }

    private func checkCount() throws {
        if options.zip64 == .never && count >= 0xFFFE {
            throw ZIPError.limit("more than 65 534 entries need ZIP64")
        }
    }

    private func time(_ modified: Date?) -> ZIPDOSDateTime {
        options.timestamp ?? ZIPDOSDateTime(modified ?? now, in: options.timeZone)
    }

    private func external(directory: Bool) -> UInt32 {
        switch options.attributes {
        case .none: 0
        case .unix: directory ? (0o040755 << 16 | 0x10) : 0o100644 << 16
        }
    }

    /// Counts the entry's local and central bytes against the limits.
    private func reserve(_ record: Record, path: String, commit: Bool = true) throws {
        let pastStart = record.offset >= Self.small
        let (sum, overflow) = projected.addingReportingOverflow(record.archiveBytes(pastStart: pastStart))
        guard !overflow, sum <= UInt64(max(options.maximumBytes, 0)) else {
            throw ZIPError.limit("archive would exceed \(options.maximumBytes) bytes")
        }
        if options.zip64 == .never && sum >= Self.small {
            throw ZIPError.limit("archives of 4 GiB need ZIP64", path: path)
        }
        if commit { projected = sum }
    }

    private func emit(_ bytes: Data) { buffer.append(bytes) }

    private func flush(ifAbove limit: Int) throws {
        guard buffer.count > limit || (limit == 0 && !buffer.isEmpty) else { return }
        try output.write(buffer)
        position += UInt64(buffer.count)
        buffer.removeAll(keepingCapacity: true)
    }
}

/// One entry's header fields.
private struct Record {
    let name: Data
    let method: UInt16
    let flags: UInt16
    let time: ZIPDOSDateTime
    var crc: UInt32
    var compressed: UInt64
    var size: UInt64
    let external: UInt32
    var offset: UInt64
    let localZip64: Bool

    private static let small: UInt64 = 0xFFFF_FFFF

    private var centralValues: [UInt64] {
        [size, compressed, offset].filter { $0 >= Self.small }
    }

    private var usesZip64: Bool { localZip64 || !centralValues.isEmpty }

    private var needed: UInt16 { usesZip64 ? 45 : 20 }

    /// Local header, data descriptor and central record, as the size limit counts them.
    func archiveBytes(pastStart: Bool) -> UInt64 {
        var bytes: UInt64 = 76 + 2 * UInt64(name.count) + compressed
        if localZip64 { bytes += 20 }
        var central = [size, compressed].filter { $0 >= Self.small }.count
        if pastStart { central += 1 }
        if central > 0 { bytes += 4 + 8 * UInt64(central) }
        if flags & 0x0008 != 0 { bytes += localZip64 ? 24 : 16 }
        return bytes
    }

    func localHeader() -> Data {
        let streamed = flags & 0x0008 != 0
        var data = Data()
        data.appendLE(UInt32(0x0403_4b50))
        data.appendLE(needed)
        data.appendLE(flags)
        data.appendLE(method)
        data.appendLE(time.time)
        data.appendLE(time.date)
        data.appendLE(streamed ? 0 : crc)
        if localZip64 {
            data.appendLE(UInt32.max)
            data.appendLE(UInt32.max)
        } else {
            data.appendLE(streamed ? 0 : UInt32(compressed))
            data.appendLE(streamed ? 0 : UInt32(size))
        }
        data.appendLE(UInt16(name.count))
        data.appendLE(UInt16(localZip64 ? 20 : 0))
        data.append(name)
        if localZip64 {
            data.appendLE(UInt16(1))
            data.appendLE(UInt16(16))
            data.appendLE(streamed ? 0 : size)
            data.appendLE(streamed ? 0 : compressed)
        }
        return data
    }

    func descriptor() -> Data {
        var data = Data()
        data.appendLE(UInt32(0x0807_4b50))
        data.appendLE(crc)
        if localZip64 {
            data.appendLE(compressed)
            data.appendLE(size)
        } else {
            data.appendLE(UInt32(compressed))
            data.appendLE(UInt32(size))
        }
        return data
    }

    func centralHeader(attributes: ZIPWriter.Attributes) -> Data {
        let values = centralValues
        let host: UInt16 = attributes == .unix ? 3 << 8 : 0
        var data = Data()
        data.appendLE(UInt32(0x0201_4b50))
        data.appendLE(host | needed)
        data.appendLE(needed)
        data.appendLE(flags)
        data.appendLE(method)
        data.appendLE(time.time)
        data.appendLE(time.date)
        data.appendLE(crc)
        data.appendLE(UInt32(min(compressed, Self.small)))
        data.appendLE(UInt32(min(size, Self.small)))
        data.appendLE(UInt16(name.count))
        data.appendLE(UInt16(values.isEmpty ? 0 : 4 + 8 * values.count))
        data.appendLE(UInt16(0))  // comment
        data.appendLE(UInt16(0))  // disk
        data.appendLE(UInt16(0))  // internal attributes
        data.appendLE(external)
        data.appendLE(UInt32(min(offset, Self.small)))
        data.append(name)
        if !values.isEmpty {
            data.appendLE(UInt16(1))
            data.appendLE(UInt16(8 * values.count))
            for value in values { data.appendLE(value) }
        }
        return data
    }
}
