import Foundation

/// Random access to the bytes of an archive through asynchronous calls, for
/// ``ZIPAsyncGrowingReader``.
public protocol ZIPAsyncByteSource: Sendable {
    /// The number of bytes that are there now.
    var count: UInt64 { get async throws }
    /// Up to `length` bytes starting at `offset`; fewer only at the end.
    /// `length` is at most 64 KiB plus the fields of one local header.
    func read(at offset: UInt64, length: Int) async throws -> Data
}

/// Receives an entry's bytes from a ``ZIPAsyncGrowingReader``.
///
/// The reader waits for each call before it unpacks more, so a slow sink
/// slows the reader down instead of filling memory.
public protocol ZIPAsyncEntrySink: Sendable {
    /// Takes the next piece of the entry, at most 64 KiB.
    func write(_ bytes: Data) async throws
    /// Called once all bytes arrived and matched their size and CRC-32. The
    /// next entry starts only after it returns, so the entry can be put in
    /// its place here.
    func finish(_ entry: ZIPCompletedEntry) async throws
    /// Called instead of ``finish(_:)``, or after it threw.
    func abort() async throws
}

extension ZIPAsyncEntrySink {
    public func finish(_ entry: ZIPCompletedEntry) async throws {}
    public func abort() async throws {}
}

/// Reads a ZIP archive that is still being written or downloaded, as
/// ``ZIPGrowingReader`` does, from an asynchronous source into asynchronous
/// sinks.
///
/// Both readers share their checks, limits and checkpoints. At most 64 KiB of
/// input and about 1 MiB of output are in memory at a time.
///
/// An entry that is cut off stays open with its sink and continues on the
/// next call. Call ``abandon()`` before letting go of a reader that stopped
/// with ``Stop/needsMoreBytes(at:minimumCount:)``: its sink is not told
/// otherwise.
public actor ZIPAsyncGrowingReader {
    /// Where a read stopped.
    public enum Stop: Sendable, Hashable {
        /// The bytes end inside the entry or structure at `offset`. A read
        /// gets no further before the source has `minimumCount` bytes; `nil`
        /// when only the bytes themselves can tell.
        case needsMoreBytes(at: UInt64, minimumCount: UInt64?)
        /// All local entries are read; the central directory starts at `offset`.
        case centralDirectory(at: UInt64)
    }

    /// The profile every entry is checked against.
    public nonisolated let profile: ZIPReadProfile
    /// Where the reader stands; it changes only after an entry was delivered.
    public var checkpoint: ZIPGrowingReader.Checkpoint { state.checkpoint }
    private var state: GrowingState
    private var open: (progress: Progress, sink: (any ZIPAsyncEntrySink)?)?
    private var isReading = false

    // Raw Deflate unpacks to at most 1 032 times its size, so pieces of this
    // size bound the output that is held until the sink took it.
    private static let deflatePiece = 1024
    private static let sinkPiece = 65_536

    /// A reader starting at `checkpoint`.
    ///
    /// - Throws: ``ZIPError`` when the checkpoint's paths break the profile.
    public init(profile: ZIPReadProfile = .stored, checkpoint: ZIPGrowingReader.Checkpoint = .start) throws {
        self.profile = profile
        state = try GrowingState(profile: profile, checkpoint: checkpoint)
    }

    /// Reads every entry that is complete in `source` from ``checkpoint`` on.
    ///
    /// `makeSink` is called once for each entry when its header passed the
    /// checks; return `nil` to check the entry without keeping its bytes. The
    /// next source must hold the same bytes as this one, followed by more.
    /// The reader looks at the source's `count` once, at the start.
    ///
    /// - Returns: Where the read stopped.
    /// - Throws: ``ZIPError`` for damage, unsupported features or exceeded
    ///   limits, an error from the source, `makeSink` or a sink, or
    ///   `CancellationError`. The checkpoint stays at the last delivered entry.
    @discardableResult
    public func read(
        _ source: any ZIPAsyncByteSource,
        into makeSink: @Sendable (ZIPLocalEntry) async throws -> (any ZIPAsyncEntrySink)? = { _ in nil }
    ) async throws -> Stop {
        guard !isReading else { throw ZIPError(.invalidEntry, "the reader is already reading") }
        isReading = true
        defer { isReading = false }
        let available = try await source.count
        while true {
            try Task.checkCancellation()
            let offset = checkpoint.offset
            if open == nil {
                if let stop = try await openEntry(at: offset, source, available: available, makeSink: makeSink) {
                    return stop
                }
            }
            guard let (progress, sink) = open else { continue }
            let completed: EntryEnd?
            do {
                completed = try await unpack(progress, into: sink, source, available: available)
                if let completed, let sink, let entry = progress.header.entry {
                    try await sink.finish(
                        ZIPCompletedEntry(
                            entry: entry, crc32: completed.crc32, compressedSize: completed.compressedSize,
                            size: completed.size, nextOffset: completed.nextOffset))
                }
            } catch {
                open = nil
                try await sink?.abort()
                throw error
            }
            guard let completed else { return .needsMoreBytes(at: offset, minimumCount: nil) }
            open = nil
            state.commit(progress.header, completed)
        }
    }

    /// Aborts the entry that a read left open, if any; the next read starts
    /// it again from its local header. Does nothing while a read is running.
    public func abandon() async throws {
        guard !isReading, let sink = open?.sink else {
            if !isReading { open = nil }
            return
        }
        open = nil
        try await sink.abort()
    }

    /// Parses the local header at `offset` and opens its entry.
    ///
    /// - Returns: Where to stop, or `nil` when the entry is open.
    private func openEntry(
        at offset: UInt64, _ source: any ZIPAsyncByteSource, available: UInt64,
        makeSink: @Sendable (ZIPLocalEntry) async throws -> (any ZIPAsyncEntrySink)?
    ) async throws -> Stop? {
        func missing(_ length: UInt64) throws -> Stop {
            .needsMoreBytes(at: offset, minimumCount: try checkedSum(offset, length, at: offset))
        }
        guard available >= offset, available - offset >= 4 else { return try missing(4) }
        if try isCentralDirectory(await load(source, offset, 4), at: offset) { return .centralDirectory(at: offset) }
        guard available - offset >= 30 else { return try missing(30) }
        var bytes = try await load(source, offset, 30)
        var lengths = FieldReader(bytes, at: offset)
        try lengths.skip(26)
        let variable = Int(try lengths.u16()) + Int(try lengths.u16())
        guard available - offset - 30 >= UInt64(variable) else { return try missing(30 + UInt64(variable)) }
        bytes.append(try await load(source, offset + 30, variable))
        let window = BoundedReader(source: WindowSource(bytes: bytes, base: offset), size: available)
        guard let header = try LocalHeader(window, at: offset, available: available, profile: profile) else {
            return try missing(30 + UInt64(variable))
        }
        if let end = header.dataEnd, end > available { return .needsMoreBytes(at: offset, minimumCount: end) }
        try state.admit(header)
        let progress = try Progress(header, profile: profile)
        var sink: (any ZIPAsyncEntrySink)?
        if let entry = header.entry { sink = try await makeSink(entry) }
        open = (progress, sink)
        return nil
    }

    private func unpack(
        _ progress: Progress, into sink: (any ZIPAsyncEntrySink)?, _ source: any ZIPAsyncByteSource, available: UInt64
    ) async throws -> EntryEnd? {
        var output = Data()
        while !progress.finished {
            try Task.checkCancellation()
            guard let length = progress.nextLength(available: available) else {
                try await flush(&output, to: sink, all: true)
                return nil
            }
            let chunk = try await load(source, progress.position, length)
            let step = progress.decompressor == nil ? Self.sinkPiece : Self.deflatePiece
            var start = chunk.startIndex
            repeat {
                let end = min(chunk.endIndex, start + step)
                try state.unpack(chunk[start..<end], of: progress) { if sink != nil { output.append(contentsOf: $0) } }
                start = end
                try await flush(&output, to: sink, all: false)
            } while start < chunk.endIndex && !progress.finished
        }
        try await flush(&output, to: sink, all: true)
        let present = progress.header.usesDescriptor ? Int(min(24, available - progress.position)) : 0
        let tail = try await load(source, progress.position, present)
        let window = BoundedReader(source: WindowSource(bytes: tail, base: progress.position), size: available)
        return try progress.complete(reader: window, available: available)
    }

    /// Hands `output` to the sink in pieces, keeping an incomplete one unless `all`.
    private func flush(_ output: inout Data, to sink: (any ZIPAsyncEntrySink)?, all: Bool) async throws {
        guard let sink, output.count >= Self.sinkPiece || (all && !output.isEmpty) else { return }
        var start = output.startIndex
        while output.endIndex - start >= Self.sinkPiece || (all && start < output.endIndex) {
            try Task.checkCancellation()
            let end = min(output.endIndex, start + Self.sinkPiece)
            try await sink.write(output.subdata(in: start..<end))
            start = end
        }
        output = output.subdata(in: start..<output.endIndex)
    }

    /// Reads exactly `length` bytes that the source said are there.
    private func load(_ source: any ZIPAsyncByteSource, _ offset: UInt64, _ length: Int) async throws -> Data {
        var data = Data()
        while data.count < length {
            let part = try await source.read(at: offset + UInt64(data.count), length: length - data.count)
            guard !part.isEmpty, part.count <= length - data.count else {
                throw ZIPError(.io, "archive changed while it was read", offset: offset)
            }
            data.append(part)
        }
        return data
    }
}

/// Bytes that were already read, at their place in the archive.
private struct WindowSource: ZIPByteSource {
    let bytes: Data
    let base: UInt64
    var count: UInt64 { base + UInt64(bytes.count) }

    func read(at offset: UInt64, length: Int) throws -> Data {
        guard offset >= base else { return Data() }
        return try ZIPDataSource(bytes).read(at: offset - base, length: length)
    }
}
