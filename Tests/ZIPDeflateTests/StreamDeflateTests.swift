import Foundation
import Testing
import ZIPDeflate
import ZIPFormat
import ZIPTestSupport

@Suite("Streaming writer with Deflate")
struct StreamDeflateTests {
    @Test func streamsDeflateEntriesThroughZlib() throws {
        let text = Data(String(repeating: "Kapitel eins, Seite zwei. ", count: 400_000).utf8)
        let noise = PatternSource(count: 3 << 20, seed: 3)
        let output = ZIPDataOutput()
        let writer = ZIPStreamWriter(to: output, options: .storeAndDeflate)
        try writer.add(.file("mimetype", Data("application/vnd.oasis.opendocument.text".utf8)))
        try writer.addFile("content.xml", from: ZIPDataSource(text), method: .deflate)
        try writer.addFile("media/noise.bin", from: noise, method: .smallest)
        try writer.addFile("leer.xml", from: ZIPDataSource(Data()), method: .deflate)
        try writer.finish()

        // Repeated text packs far beyond the default ratio of 200.
        var profile = ZIPReadProfile.storeAndDeflate
        profile.limits.maximumRatio = 5_000
        let reader = try ZIPReader(data: output.data, profile: profile)
        #expect(reader.entries.map(\.method) == [.stored, .deflate, .deflate, .deflate])
        #expect(reader.entries[1].compressedSize < reader.entries[1].size / 50)
        let content = try reader.data(for: reader.entries[1])
        #expect(content == text)
        let media = try reader.data(for: reader.entries[2])
        #expect(media == noise.bytes)
        #expect(try reader.data(for: reader.entries[3]).isEmpty)
    }

    @Test func deflateStreamMatchesOneShotDecompression() throws {
        for size in [0, 1, 65_535, 65_536, 65_537, 1 << 20] {
            let source = PatternSource(count: UInt64(size), seed: UInt64(size))
            let stream = try ZlibDeflateStream()
            var compressed = Data()
            var offset: UInt64 = 0
            repeat {
                let piece = try source.read(at: offset, length: 40_000)
                offset += UInt64(piece.count)
                try stream.compress(piece, finish: offset == source.count) { compressed.append($0) }
            } while offset < source.count
            let archive = try ZIPWriter.write([.file("x", source.bytes, method: .deflate)], options: .storeAndDeflate)
            // Same zlib, same level: the streamed bytes decode to the same contents.
            let reader = try ZIPReader(data: archive, profile: .storeAndDeflate)
            #expect(try reader.data(for: reader.entries[0]) == source.bytes)
            let inflater = try ZlibInflater()
            var unpacked = Data()
            let result = try compressed.withUnsafeBytes { bytes in
                try inflater.decompress(bytes) { unpacked.append(contentsOf: $0) }
            }
            #expect(result.finished)
            #expect(unpacked == source.bytes, "size \(size)")
        }
    }
}
