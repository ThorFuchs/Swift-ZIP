import Foundation
import Testing
import ZIPFormat
import ZIPTestSupport

private let zip64Profile = ZIPReadProfile(limits: .zip64Archives, zip64: true)

private func stream(
    _ options: ZIPWriter.Options = .deterministic, _ body: (ZIPStreamWriter) throws -> Void
) throws -> Data {
    let output = ZIPDataOutput()
    let writer = ZIPStreamWriter(to: output, options: options)
    try body(writer)
    let size = try writer.finish()
    #expect(size == UInt64(output.data.count))
    return output.data
}

private func errorKind(_ body: () throws -> Void) -> ZIPError.Kind? {
    do {
        try body()
        return nil
    } catch let error as ZIPError {
        return error.kind
    } catch {
        return nil
    }
}

@Suite("Streaming writer")
struct StreamWriterTests {
    let entries: [ZIPWriter.Entry] = [
        .file("mimetype", Data("application/epub+zip".utf8)), .directory("OEBPS"),
        .file("OEBPS/content.opf", Data(repeating: 0x41, count: 70_000)), .file("leer.txt", Data()),
    ]

    @Test func writesTheSameBytesAsTheInMemoryWriter() throws {
        let whole = try ZIPWriter.write(entries)
        let streamed = try stream { writer in
            for entry in entries { try writer.add(entry) }
        }
        #expect(streamed == whole)
        var options = ZIPWriter.Options.deterministic
        options.zip64 = .whenNeeded
        #expect(try ZIPWriter.write(entries, options: options) == whole)
    }

    @Test func streamsFilesWithDataDescriptors() throws {
        let source = PatternSource(count: 300_000)
        let data = try stream { writer in
            try writer.add(.file("mimetype", Data("application/epub+zip".utf8)))
            try writer.addFile("media/a.bin", from: source)
            try writer.addFile("media/empty.bin", from: ZIPDataSource(Data()))
        }
        let reader = try ZIPReader(data: data, profile: .stored)
        #expect(reader.entries.map(\.path) == ["mimetype", "media/a.bin", "media/empty.bin"])
        #expect(reader.entries[1].crc32 == CRC32.checksum(source.bytes))
        let again = try reader.data(for: reader.entries[1])
        #expect(again == source.bytes)
        #expect(try reader.data(for: reader.entries[2]).isEmpty)
        // The first entry keeps its sizes in the local header, so EPUB and ODT readers find `mimetype` at once.
        #expect(data.subdata(in: 6..<8) == Data([0x00, 0x08]))
        #expect(data.subdata(in: 30..<38) == Data("mimetype".utf8))
    }

    @Test func writesFilesThroughAFileHandle() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: url) }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        let writer = ZIPStreamWriter(to: ZIPFileOutput(handle), options: .deterministic)
        let source = PatternSource(count: 1 << 20, seed: 7)
        try writer.addFile("big.bin", from: source)
        try writer.add(.file("small.txt", Data("small".utf8)))
        let size = try writer.finish()
        try handle.close()
        let reader = try ZIPReader(ZIPFileSource(url: url), profile: .stored)
        #expect(reader.entries.count == 2)
        var sink = RecordingSink(keepsData: false)
        try reader.extract(reader.entries[0], to: &sink)
        #expect(sink.largestChunk <= 65_536)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.size] as? NSNumber)?.uint64Value == size)
    }

    @Test func writesZIP64OnlyWhenTheEntryCountNeedsIt() throws {
        var options = ZIPWriter.Options.deterministic
        options.names = .generated
        options.zip64 = .whenNeeded
        let names = (0..<70_000).map { "e/\($0).txt" }
        let data = try stream(options) { writer in
            for name in names { try writer.add(.file(name, Data(name.utf8))) }
        }
        let reader = try ZIPReader(data: data, profile: zip64Profile)
        #expect(reader.entries.count == 70_000)
        let last = try reader.data(for: reader.entries[69_999])
        #expect(last == Data("e/69999.txt".utf8))
        #expect(errorKind { _ = try ZIPReader(data: data, profile: .stored) } == .unsupported)

        options.zip64 = .never
        let kind = errorKind {
            _ = try stream(options) { writer in
                for name in names { try writer.add(.file(name, Data())) }
            }
        }
        #expect(kind == .limitExceeded)
    }

    @Test func refusesNamesAcrossBothKindsOfEntries() throws {
        let writer = ZIPStreamWriter(to: ZIPDataOutput())
        try writer.add(.directory("Bilder"))
        let collision = errorKind { try writer.addFile("bilder", from: ZIPDataSource(Data([1]))) }
        #expect(collision == .invalidEntry)
        // A failed writer refuses everything afterwards.
        #expect(errorKind { try writer.add(.file("x.txt", Data())) } == .invalidEntry)
        #expect(errorKind { try writer.finish() } == .invalidEntry)
    }

    @Test func refusesAFinishedArchive() throws {
        let writer = ZIPStreamWriter(to: ZIPDataOutput())
        try writer.finish()
        #expect(errorKind { try writer.add(.file("x.txt", Data())) } == .invalidEntry)
    }

    @Test func reportsASourceThatEndsEarly() {
        let writer = ZIPStreamWriter(to: ZIPDataOutput())
        let kind = errorKind { try writer.addFile("a.bin", from: PatternSource(count: 200_000, available: 100_000)) }
        #expect(kind == .io)
    }

    @Test func refusesDeflateWithoutAStreamingCompressor() {
        let writer = ZIPStreamWriter(to: ZIPDataOutput())
        let kind = errorKind { try writer.addFile("a.bin", from: PatternSource(count: 10), method: .deflate) }
        #expect(kind == .invalidEntry)
    }

    @Test func keepsToTheSizeLimit() {
        var options = ZIPWriter.Options.deterministic
        options.maximumBytes = 100_000
        let writer = ZIPStreamWriter(to: ZIPDataOutput(), options: options)
        let kind = errorKind { try writer.addFile("a.bin", from: PatternSource(count: 200_000)) }
        #expect(kind == .limitExceeded)
    }

    @Test func stopsWhenCancelled() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let writer = ZIPStreamWriter(to: ZIPDataOutput())
            try writer.addFile("a.bin", from: PatternSource(count: 1 << 20))
        }
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }
}
