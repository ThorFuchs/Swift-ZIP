import Foundation
import Testing
import ZIPDeflate
import ZIPFormat
import ZIPTestSupport

private func deflated(_ data: Data) throws -> Data { try ZlibDeflater().deflate(data) }

private func deflateEntry(_ name: String, _ contents: Data) throws -> RawEntry {
    RawEntry(name, try deflated(contents), contents: contents, method: 8)
}

private func kind(_ data: Data, profile: ZIPReadProfile = .storeAndDeflate) -> ZIPError.Kind? {
    do {
        let reader = try ZIPReader(data: data, profile: profile)
        for entry in reader.entries { _ = try reader.data(for: entry) }
        return nil
    } catch let error as ZIPError {
        return error.kind
    } catch {
        return nil
    }
}

private let generous = ZIPReadProfile.storeAndDeflate.with(
    limits: ZIPLimits(maximumEntries: 10, maximumEntryBytes: 1 << 30, maximumTotalBytes: 1 << 30, maximumRatio: 100_000)
)

extension ZIPReadProfile {
    fileprivate func with(limits: ZIPLimits) -> ZIPReadProfile {
        var profile = self
        profile.limits = limits
        return profile
    }
}

@Suite("Store and Deflate profile")
struct DeflateProfileTests {
    @Test func roundTripsMixedMethods() throws {
        let text = Data(String(repeating: "Store and Deflate. ", count: 400).utf8)
        let entries: [ZIPWriter.Entry] = [
            .file("mimetype", Data("application/epub+zip".utf8)),
            .file("text.txt", text, method: .smallest),
            .file("forced.bin", Data([1, 2, 3]), method: .deflate),
            .file("empty.txt", Data(), method: .deflate),
        ]
        let archive = try ZIPWriter.write(entries, options: .storeAndDeflate)
        let reader = try ZIPReader(data: archive, profile: .storeAndDeflate)
        #expect(reader.entries.map(\.method) == [.stored, .deflate, .deflate, .deflate])
        #expect(try reader.entries.map { try reader.data(for: $0) } == entries.map(\.data))
        let again = try ZIPWriter.write(entries, options: .storeAndDeflate)
        #expect(archive == again)
    }

    @Test func storedProfileRefusesDeflate() throws {
        let archive = try ZIPWriter.write([.file("a", Data(count: 1000), method: .deflate)], options: .storeAndDeflate)
        #expect(kind(archive, profile: .stored) == .unsupported)
        #expect(kind(archive, profile: ZIPReadProfile.stored.withDeflate()) == nil)
    }

    @Test func stopsWhenAnEntryUnpacksToMoreThanDeclared() throws {
        // A bomb that lies about its size: 4 MiB declared as 64 KiB.
        var liar = try deflateEntry("liar.bin", Data(count: 4 << 20))
        liar.size = 65_536
        liar.crc = CRC32.checksum(Data(count: 65_536))
        var sink = RecordingSink(keepsData: false)
        let reader = try ZIPReader(data: RawArchive([liar]).build(), profile: generous)
        #expect(throws: ZIPError.self) { try reader.extract(reader.entries[0], to: &sink) }
        #expect(sink.aborted && !sink.finished)
        // Nothing past the declared size reached the sink.
        #expect(sink.chunks * 65_536 <= 65_536 + 65_536)
    }

    @Test func checksDeflateStreams() throws {
        let contents = Data(String(repeating: "abcdefgh", count: 2000).utf8)
        var short = try deflateEntry("short.txt", contents)
        short.size = UInt32(contents.count + 1)
        #expect(kind(RawArchive([short]).build(), profile: generous) == .corrupt)

        var truncated = try deflateEntry("truncated.txt", contents)
        truncated.payload = truncated.payload.prefix(truncated.payload.count / 2)
        #expect(kind(RawArchive([truncated]).build(), profile: generous) == .corrupt)

        var trailing = try deflateEntry("trailing.txt", contents)
        trailing.payload.append(contentsOf: [0, 0, 0, 0])
        #expect(kind(RawArchive([trailing]).build(), profile: generous) == .corrupt)

        var garbage = try deflateEntry("garbage.txt", contents)
        garbage.payload = Data(repeating: 0xFF, count: garbage.payload.count)
        #expect(kind(RawArchive([garbage]).build(), profile: generous) == .corrupt)

        var crc = try deflateEntry("crc.txt", contents)
        crc.crc = 7
        #expect(kind(RawArchive([crc]).build(), profile: generous) == .checksumMismatch)
    }

    @Test func checksTheRatioBeforeUnpacking() throws {
        let bomb = try deflateEntry("zeros.bin", Data(count: 8 << 20))
        let archive = RawArchive([bomb]).build()
        #expect(kind(archive) == .limitExceeded)
        #expect(kind(archive, profile: generous) == nil)
    }

    @Test func readsDataDescriptorsAfterDeflate() throws {
        var entry = try deflateEntry("a.txt", Data(String(repeating: "descriptor ", count: 300).utf8))
        entry.descriptor = .signed
        var second = try deflateEntry("b.txt", Data("b".utf8))
        second.descriptor = .unsigned
        #expect(kind(RawArchive([entry, second]).build()) == nil)
    }

    @Test func unpacksLargeEntriesInBoundedChunks() throws {
        let size = 64 << 20
        let archive = try ZIPWriter.write(
            [.file("large.bin", Data(count: size), method: .deflate)],
            options: ZIPWriter.Options(maximumBytes: 1 << 30, compressor: ZlibDeflater()))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: url) }
        try archive.write(to: url)
        // Zeros deflate about 1 000:1, past the ratio of the large profile.
        var limits = ZIPLimits.largeArchives
        limits.maximumRatio = 2_000
        let reader = try ZIPReader(
            ZIPFileSource(url: url), profile: ZIPReadProfile.storeAndDeflate.with(limits: limits))
        var sink = RecordingSink(keepsData: false)
        try reader.extract(reader.entries[0], to: &sink)
        #expect(sink.finished)
        #expect(sink.largestChunk == 65_536 && sink.chunks == size / 65_536)
    }

    @Test func cancelsWhileInflating() async throws {
        let archive = try ZIPWriter.write(
            [.file("large.bin", Data(count: 4 << 20), method: .deflate)], options: .storeAndDeflate)
        let reader = try ZIPReader(data: archive, profile: generous)
        let task = Task {
            var sink = RecordingSink(keepsData: false) { chunks in
                if chunks == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            do {
                try reader.extract(reader.entries[0], to: &sink)
                return (sink, nil as (any Error)?)
            } catch {
                return (sink, error)
            }
        }
        let (sink, error) = await task.value
        // The compressed entry fits one read; cancellation still stops the
        // inflation between two pieces of output.
        #expect(error is CancellationError)
        #expect(sink.aborted && !sink.finished && sink.chunks == 2)
    }
}

/// Container layouts of the document formats. The format rules stay with
/// each writer; these show that the generic writer produces them exactly
/// and reproducibly.
@Suite("Document containers")
struct DocumentContainerTests {
    private func check(_ archive: Data, mimetype: String) throws {
        // The first local header: stored, no extra field, name "mimetype", then the type.
        #expect(archive[8] == 0 && archive[28] == 0)
        #expect(archive.subdata(in: 30..<38) == Data("mimetype".utf8))
        #expect(archive.subdata(in: 38..<(38 + mimetype.utf8.count)) == Data(mimetype.utf8))
    }

    @Test func epub() throws {
        let entries: [ZIPWriter.Entry] = [
            .file("mimetype", Data("application/epub+zip".utf8)),
            .file("META-INF/container.xml", Data("<container/>".utf8), method: .smallest),
            .file("OEBPS/content.opf", Data("<package/>".utf8), method: .smallest),
            .file("OEBPS/chapter-1.xhtml", Data(String(repeating: "<p>Text</p>", count: 200).utf8), method: .smallest),
        ]
        let archive = try ZIPWriter.write(entries, options: .storeAndDeflate)
        try check(archive, mimetype: "application/epub+zip")
        let again = try ZIPWriter.write(entries, options: .storeAndDeflate)
        #expect(archive == again)
        #expect(try ZIPReader(data: archive, profile: .storeAndDeflate).entries.count == 4)
    }

    @Test func odt() throws {
        let entries: [ZIPWriter.Entry] = [
            .file("mimetype", Data("application/vnd.oasis.opendocument.text".utf8)),
            .file("content.xml", Data("<office:document-content/>".utf8), method: .smallest),
            .file("META-INF/manifest.xml", Data("<manifest:manifest/>".utf8), method: .smallest),
        ]
        try check(
            try ZIPWriter.write(entries, options: .storeAndDeflate), mimetype: "application/vnd.oasis.opendocument.text"
        )
    }

    @Test func docx() throws {
        let entries: [ZIPWriter.Entry] = [
            .file("[Content_Types].xml", Data("<Types/>".utf8), method: .smallest),
            .file("_rels/.rels", Data("<Relationships/>".utf8), method: .smallest),
            .file("word/document.xml", Data("<w:document/>".utf8), method: .smallest),
        ]
        let archive = try ZIPWriter.write(entries, options: .storeAndDeflate)
        let reader = try ZIPReader(data: archive, profile: .storeAndDeflate)
        #expect(reader.entries.map(\.path) == ["[Content_Types].xml", "_rels/.rels", "word/document.xml"])
        let again = try ZIPWriter.write(entries, options: .storeAndDeflate)
        #expect(archive == again)
    }
}
