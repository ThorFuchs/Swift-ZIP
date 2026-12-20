import Foundation
import Testing
import ZIPDeflate
import ZIPFormat
import ZIPTestSupport

/// Keeps each finished entry and counts aborted attempts.
private final class Collector: @unchecked Sendable {
    var finished: [String: Data] = [:]
    var aborted = 0
    var made = 0

    func sink(for entry: ZIPLocalEntry) -> any ZIPEntrySink {
        made += 1
        return Sink(path: entry.path, collector: self)
    }

    struct Sink: ZIPEntrySink {
        let path: String
        let collector: Collector
        var data = Data()
        mutating func write(_ bytes: UnsafeRawBufferPointer) throws { data.append(contentsOf: bytes) }
        mutating func finish() throws { collector.finished[path] = data }
        mutating func abort() { collector.aborted += 1 }
    }
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("Growing archives with Deflate")
struct GrowingDeflateTests {
    let text = Data(String(repeating: "Ein Satz im Export, der weiter wächst. ", count: 20_000).utf8)
    let noise = PatternSource(count: 400_000, seed: 5)

    /// An archive as a streaming tool writes it: Deflate entries with data descriptors.
    func streamedArchive(zip64: Bool = false) throws -> Data {
        var options = ZIPWriter.Options.storeAndDeflate
        options.zip64 = zip64 ? .whenNeeded : .never
        let output = ZIPDataOutput()
        let writer = ZIPStreamWriter(to: output, options: options)
        try writer.add(.file("mimetype", Data("application/epub+zip".utf8)))
        try writer.addFile("export/chat.json", from: ZIPDataSource(text), method: .deflate)
        try writer.addFile("export/media.bin", from: noise, method: .deflate)
        try writer.add(.file("export/klein.txt", Data("klein".utf8), method: .deflate))
        try writer.finish()
        return output.data
    }

    @Test func readsDeflateEntriesWithDescriptorsAsTheyArrive() throws {
        let archive = try streamedArchive()
        let growing = try ZIPGrowingReader(profile: .storeAndDeflate)
        let collector = Collector()
        var last = ZIPGrowingReader.Stop.needsMoreBytes(at: 0)
        for length in stride(from: 0, to: archive.count, by: 4093) + [archive.count] {
            last = try growing.read(ZIPDataSource(archive.prefix(length)), into: collector.sink)
        }
        guard case .centralDirectory = last else {
            Issue.record("stopped at \(last)")
            return
        }
        #expect(collector.finished["export/chat.json"] == text)
        #expect(collector.finished["export/media.bin"] == noise.bytes)
        #expect(collector.finished["export/klein.txt"] == Data("klein".utf8))
        // Entries whose size comes after their bytes stay open and continue: one sink each, none aborted.
        #expect(collector.aborted == 0)
        #expect(collector.made == 4)
        #expect(growing.checkpoint.unpackedBytes == UInt64(20 + text.count + Int(noise.count) + 5))
    }

    @Test func abandonsAnOpenEntry() throws {
        let archive = try streamedArchive()
        let growing = try ZIPGrowingReader(profile: .storeAndDeflate)
        let collector = Collector()
        let stop = try growing.read(ZIPDataSource(archive.prefix(5_000)), into: collector.sink)
        #expect(stop == .needsMoreBytes(at: growing.checkpoint.offset))
        // The text packs into a few kilobytes; the noise after it is still arriving.
        #expect(collector.made == 3 && collector.aborted == 0)
        #expect(collector.finished["export/chat.json"] == text)
        growing.abandon()
        #expect(collector.aborted == 1)
        // The entry starts over with a new sink.
        try growing.read(ZIPDataSource(archive), into: collector.sink)
        #expect(collector.finished["export/media.bin"] == noise.bytes)
        #expect(collector.made == 5)
    }

    @Test func readsEveryCutOfASmallArchive() throws {
        let archive = try ZIPWriter.write(
            [.file("a.txt", Data("Hallo".utf8), method: .deflate), .file("b.txt", Data(repeating: 7, count: 3000))],
            options: .storeAndDeflate)
        for cut in 0...archive.count {
            let growing = try ZIPGrowingReader(profile: .storeAndDeflate)
            try growing.read(ZIPDataSource(archive.prefix(cut)))
            let resumed = try ZIPGrowingReader(profile: .storeAndDeflate, checkpoint: growing.checkpoint)
            guard case .centralDirectory = try resumed.read(ZIPDataSource(archive)) else {
                Issue.record("cut \(cut) did not finish")
                return
            }
            #expect(resumed.checkpoint.entries == 2)
        }
    }

    @Test func readsZIP64Descriptors() throws {
        let archive = try streamedArchive(zip64: true)
        let profile = ZIPReadProfile(limits: .zip64Archives, zip64: true).withDeflate()
        let growing = try ZIPGrowingReader(profile: profile)
        let collector = Collector()
        try growing.read(ZIPDataSource(archive), into: collector.sink)
        #expect(collector.finished.count == 4)
    }

    @Test func stopsADeflateBombWithoutSizes() throws {
        let zeros = Data(count: 32 << 20)
        let output = ZIPDataOutput()
        var options = ZIPWriter.Options.storeAndDeflate
        options.maximumBytes = .max
        let writer = ZIPStreamWriter(to: output, options: options)
        try writer.addFile("bomb.bin", from: ZIPDataSource(zeros), method: .deflate)
        try writer.finish()
        let growing = try ZIPGrowingReader(profile: .storeAndDeflate)
        #expect(throws: ZIPError.self) { try growing.read(ZIPDataSource(output.data)) }
        #expect(growing.checkpoint.entries == 0)
    }

    @Test func damagedArchivesNeverTrap() throws {
        let archive = try ZIPWriter.write(
            [
                .file("mimetype", Data("application/epub+zip".utf8)),
                .file("OEBPS/text.xhtml", Data(String(repeating: "<p>Absatz</p>\n", count: 80).utf8), method: .deflate),
            ], options: .storeAndDeflate)
        var generator = SplitMix64(state: 0x6B0E)
        for round in 0..<2000 {
            var damaged = archive
            let index = Int.random(in: 0..<damaged.count, using: &generator)
            damaged[index] ^= UInt8.random(in: 1...255, using: &generator)
            let cut = round % 2 == 0 ? damaged.count : Int.random(in: 0..<damaged.count, using: &generator)
            do {
                try ZIPGrowingReader(profile: .storeAndDeflate).read(ZIPDataSource(damaged.prefix(cut)))
            } catch is ZIPError {
            }
        }
    }
}
