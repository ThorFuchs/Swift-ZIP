import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Random access to the bytes of an archive.
///
/// The reader asks only for bounded ranges, at most 64 KiB at a time, so an
/// archive on disk is never loaded whole. The source must not change while a
/// ``ZIPReader`` uses it; a short read is reported as damage.
public protocol ZIPByteSource: Sendable {
    /// The number of bytes in the archive.
    var count: UInt64 { get }
    /// Up to `length` bytes starting at `offset`; fewer only at the end.
    func read(at offset: UInt64, length: Int) throws -> Data
}

/// An archive held in memory.
public struct ZIPDataSource: ZIPByteSource {
    private let data: Data

    /// Wraps `data`.
    public init(_ data: Data) { self.data = data }

    public var count: UInt64 { UInt64(data.count) }

    public func read(at offset: UInt64, length: Int) throws -> Data {
        guard length >= 0 else { throw ZIPError(.io, "negative read length", offset: offset) }
        guard offset < UInt64(data.count) else { return Data() }
        let start = data.startIndex + Int(offset)
        return data.subdata(in: start..<(start + min(length, data.endIndex - start)))
    }
}

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
/// An archive in a file, read with `pread` so large archives stay on disk.
///
/// The file is opened read-only when the source is created and closed when
/// the source is released. Its size is taken once; the reader treats a file
/// that changes afterwards as damaged.
public final class ZIPFileSource: ZIPByteSource, @unchecked Sendable {
    // The descriptor is immutable and pread keeps no shared offset, so
    // concurrent reads are safe.
    private let descriptor: Int32
    public let count: UInt64

    /// Opens the file at `url` for reading. Symbolic links are refused unless
    /// `followSymbolicLinks` is `true`.
    public init(url: URL, followSymbolicLinks: Bool = false) throws {
        let flags = O_RDONLY | O_CLOEXEC | (followSymbolicLinks ? 0 : O_NOFOLLOW)
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, flags) } ?? -1
        }
        guard descriptor >= 0 else { throw ZIPError(.io, "cannot open archive (errno \(errno))") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            close(descriptor)
            throw ZIPError(.io, "archive is not a regular file")
        }
        self.descriptor = descriptor
        self.count = UInt64(info.st_size)
    }

    deinit { close(descriptor) }

    public func read(at offset: UInt64, length: Int) throws -> Data {
        guard length >= 0, offset <= UInt64(Int64.max) - UInt64(length) else {
            throw ZIPError(.io, "invalid read", offset: offset)
        }
        var data = Data(count: length)
        var total = 0
        while total < length {
            let result = data.withUnsafeMutableBytes { buffer in
                pread(descriptor, buffer.baseAddress! + total, length - total, off_t(offset) + off_t(total))
            }
            if result < 0 {
                if errno == EINTR { continue }
                throw ZIPError(.io, "read failed (errno \(errno))", offset: offset + UInt64(total))
            }
            if result == 0 { break }
            total += result
        }
        data.count = total
        return data
    }
}
#endif

/// Reads exactly the requested range or reports the archive as truncated.
struct BoundedReader {
    let source: any ZIPByteSource
    let size: UInt64

    func read(_ offset: UInt64, _ length: Int, _ what: String) throws -> Data {
        let end = try checkedSum(offset, UInt64(length), at: offset)
        guard end <= size else { throw ZIPError.corrupt("truncated \(what)", at: offset) }
        var data = Data()
        data.reserveCapacity(length)
        var position = 0
        while position < length {
            let part = try source.read(at: offset + UInt64(position), length: min(65_536, length - position))
            guard !part.isEmpty else { throw ZIPError.corrupt("archive changed while reading \(what)", at: offset) }
            data.append(part)
            position += part.count
        }
        return data
    }
}

/// Little-endian fields of a structure read into memory.
struct FieldReader {
    let bytes: Data
    let base: UInt64
    private(set) var position = 0

    init(_ bytes: Data, at base: UInt64) {
        self.bytes = bytes
        self.base = base
    }

    var remaining: Int { bytes.count - position }

    mutating func skip(_ count: Int) throws { _ = try take(count) }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else {
            throw ZIPError.corrupt("structure ends early", at: base + UInt64(position))
        }
        let start = bytes.startIndex + position
        position += count
        return bytes.subdata(in: start..<(start + count))
    }

    mutating func u16() throws -> UInt16 { UInt16(truncatingIfNeeded: try integer(2)) }
    mutating func u32() throws -> UInt32 { UInt32(truncatingIfNeeded: try integer(4)) }
    mutating func u64() throws -> UInt64 { try integer(8) }

    private mutating func integer(_ width: Int) throws -> UInt64 {
        guard width <= remaining else {
            throw ZIPError.corrupt("structure ends early", at: base + UInt64(position))
        }
        var value: UInt64 = 0
        let start = bytes.startIndex + position
        for index in 0..<width { value |= UInt64(bytes[start + index]) << (8 * index) }
        position += width
        return value
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var encoded = value.littleEndian
        Swift.withUnsafeBytes(of: &encoded) { append(contentsOf: $0) }
    }
}
