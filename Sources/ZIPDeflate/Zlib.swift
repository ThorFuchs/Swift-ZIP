import CZIPDeflateZlib
import Foundation
import ZIPFormat

/// Raw Deflate decompression through the system zlib, for one entry.
public final class ZlibInflater: ZIPDecompressor {
    // zlib keeps internal pointers to its stream, so it needs a stable address.
    private let stream: UnsafeMutablePointer<z_stream>
    private var buffer = [UInt8](repeating: 0, count: 65_536)
    private var ended = false

    /// Starts a raw Deflate stream.
    public init() throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        let status = inflateInit2_(stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deinitialize(count: 1)
            stream.deallocate()
            throw ZIPError(.unsupported, "zlib is unavailable (\(status))")
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    public func decompress(
        _ input: UnsafeRawBufferPointer, output: (UnsafeRawBufferPointer) throws -> Void
    ) throws -> (consumed: Int, finished: Bool) {
        guard !ended else { return (0, true) }
        var consumed = 0
        while true {
            let (used, produced, status) = step(input, from: consumed)
            consumed += used
            if produced > 0 {
                try buffer.withUnsafeBytes { try output(UnsafeRawBufferPointer(rebasing: $0[..<produced])) }
            }
            switch status {
            case Z_STREAM_END:
                ended = true
                return (consumed, true)
            case Z_OK, Z_BUF_ERROR:
                // Keep going while there is input left or the output buffer filled up.
                if consumed == input.count && produced < buffer.count { return (consumed, false) }
                if used == 0 && produced == 0 { return (consumed, false) }
            case Z_MEM_ERROR:
                throw ZIPError(.limitExceeded, "zlib ran out of memory")
            default:
                throw ZIPError(.corrupt, "invalid Deflate data")
            }
        }
    }

    /// One inflate call; the pointers into `input` and `buffer` don't outlive it.
    private func step(_ input: UnsafeRawBufferPointer, from offset: Int) -> (Int, Int, Int32) {
        let available = input.count - offset
        stream.pointee.next_in =
            available > 0
            ? UnsafeMutablePointer(
                mutating: input.baseAddress!.advanced(by: offset).assumingMemoryBound(to: Bytef.self))
            : nil
        stream.pointee.avail_in = uInt(available)
        defer {
            stream.pointee.next_in = nil
            stream.pointee.next_out = nil
        }
        return buffer.withUnsafeMutableBytes { out in
            stream.pointee.next_out = out.baseAddress!.assumingMemoryBound(to: Bytef.self)
            stream.pointee.avail_out = uInt(out.count)
            let status = inflate(stream, Z_NO_FLUSH)
            return (available - Int(stream.pointee.avail_in), out.count - Int(stream.pointee.avail_out), status)
        }
    }
}

/// Raw Deflate compression through the system zlib.
///
/// The output depends on the zlib version, so archives with Deflate entries
/// are reproducible only with the same zlib. Use stored entries where bytes
/// must match everywhere.
public struct ZlibDeflater: ZIPCompressor {
    /// The zlib level, 0–9; -1 is zlib's default (6).
    public var level: Int32

    /// Creates a compressor.
    public init(level: Int32 = Z_DEFAULT_COMPRESSION) { self.level = level }

    public func deflate(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard
            deflateInit2_(
                &stream, level, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
                Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw ZIPError(.unsupported, "zlib is unavailable") }
        defer { deflateEnd(&stream) }
        guard data.count < Int(uInt.max) else { throw ZIPError(.limitExceeded, "entry too large to compress") }
        var output = Data(count: Int(deflateBound(&stream, uLong(data.count))))
        let status = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { out -> Int32 in
                stream.next_in = input.baseAddress.map {
                    UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: Bytef.self))
                }
                stream.avail_in = uInt(input.count)
                stream.next_out = out.baseAddress!.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(out.count)
                return CZIPDeflateZlib.deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { throw ZIPError(.corrupt, "zlib could not compress the entry") }
        output.count = Int(stream.total_out)
        return output
    }
}

extension ZlibDeflater {
    /// A zlib stream for one entry at this level.
    public func makeStream() throws -> (any ZIPCompressionStream)? {
        try ZlibDeflateStream(level: level)
    }
}

/// Raw Deflate compression of one entry in pieces through the system zlib.
public final class ZlibDeflateStream: ZIPCompressionStream {
    // zlib keeps internal pointers to its stream, so it needs a stable address.
    private let stream: UnsafeMutablePointer<z_stream>
    private var buffer = [UInt8](repeating: 0, count: 65_536)
    private var ended = false

    /// Starts a raw Deflate stream at `level`.
    public init(level: Int32 = Z_DEFAULT_COMPRESSION) throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        let status = deflateInit2_(
            stream, level, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deinitialize(count: 1)
            stream.deallocate()
            throw ZIPError(.unsupported, "zlib is unavailable (\(status))")
        }
    }

    deinit {
        deflateEnd(stream)
        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    public func compress(_ input: Data, finish: Bool, output: (Data) throws -> Void) throws {
        guard !ended else { throw ZIPError(.invalidEntry, "Deflate stream already finished") }
        guard input.count < Int(uInt.max) else { throw ZIPError(.limitExceeded, "piece too large to compress") }
        try input.withUnsafeBytes { bytes in
            stream.pointee.next_in = bytes.baseAddress.map {
                UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: Bytef.self))
            }
            stream.pointee.avail_in = uInt(bytes.count)
            defer { stream.pointee.next_in = nil }
            while true {
                let (produced, status) = step(flush: finish ? Z_FINISH : Z_NO_FLUSH)
                if produced > 0 { try output(Data(buffer[..<produced])) }
                switch status {
                case Z_STREAM_END:
                    ended = true
                    return
                case Z_OK, Z_BUF_ERROR:
                    // Done with this piece once zlib took all input and had room to spare.
                    if !finish && stream.pointee.avail_in == 0 && produced < buffer.count { return }
                    if status == Z_BUF_ERROR && produced == 0 && !finish { return }
                default:
                    throw ZIPError(.corrupt, "zlib could not compress the entry (\(status))")
                }
            }
        }
    }

    private func step(flush: Int32) -> (Int, Int32) {
        defer { stream.pointee.next_out = nil }
        return buffer.withUnsafeMutableBytes { out in
            stream.pointee.next_out = out.baseAddress!.assumingMemoryBound(to: Bytef.self)
            stream.pointee.avail_out = uInt(out.count)
            let status = CZIPDeflateZlib.deflate(stream, flush)
            return (out.count - Int(stream.pointee.avail_out), status)
        }
    }
}

extension ZIPReadProfile {
    /// Store and Deflate through zlib, strict names, document limits.
    public static var storeAndDeflate: ZIPReadProfile {
        ZIPReadProfile(inflater: { try ZlibInflater() })
    }

    /// This profile with Deflate through zlib enabled.
    public func withDeflate() -> ZIPReadProfile {
        var profile = self
        profile.inflater = { try ZlibInflater() }
        return profile
    }
}

extension ZIPWriter.Options {
    /// Store or Deflate through zlib, whichever is smaller, with portable
    /// names and the fixed 1980 timestamp.
    public static var storeAndDeflate: ZIPWriter.Options {
        ZIPWriter.Options(compressor: ZlibDeflater())
    }
}
