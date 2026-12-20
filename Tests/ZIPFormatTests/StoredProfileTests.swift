import Foundation
import Testing
import ZIPFormat
import ZIPTestSupport

/// The input of the writer comparison in the package probe: an EPUB-style
/// `mimetype` and one page.
private let probeInput: [(name: String, data: Data)] = [
    ("mimetype", Data("application/epub+zip".utf8)),
    ("pages/one.txt", Data(repeating: 65, count: 4096)),
]

@Suite("CRC-32")
struct CRC32Tests {
    @Test func knownValues() {
        #expect(CRC32.checksum(Data()) == 0)
        #expect(CRC32.checksum(Data("123456789".utf8)) == 0xCBF4_3926)
        #expect(CRC32.checksum(Data("hello".utf8)) == 0x3610_A686)
    }

    @Test func incrementalEqualsWhole() {
        var generator = SystemRandomNumberGenerator()
        let data = Data((0..<100_003).map { _ in UInt8.random(in: 0...255, using: &generator) })
        var crc = CRC32()
        var index = 0
        for step in [1, 7, 8, 9, 4096, 65_536] where index < data.count {
            crc.update(data[index..<min(index + step, data.count)])
            index += step
        }
        crc.update(data[min(index, data.count)...])
        // The bitwise definition, without tables.
        var bitwise: UInt32 = 0xFFFF_FFFF
        for byte in data {
            bitwise ^= UInt32(byte)
            for _ in 0..<8 { bitwise = (bitwise >> 1) ^ (bitwise & 1 == 1 ? 0xEDB8_8320 : 0) }
        }
        #expect(crc.value == ~bitwise)
        #expect(CRC32.checksum(data) == ~bitwise)
    }
}

@Suite("Deterministic Store profile")
struct StoredProfileTests {
    @Test func matchesTheMarkdownEngineWriterByteForByte() throws {
        let inputs: [[(name: String, data: Data)]] = [
            probeInput,
            [("a", Data())],
            [("OEBPS/content.opf", Data("<package/>".utf8)), ("OEBPS/[1].xhtml", Data(count: 70_000))],
            (0..<300).map { ("pages/page-\($0).png", Data(repeating: UInt8($0 % 256), count: $0)) },
        ]
        for input in inputs {
            #expect(try StoredZIPArchive.encode(input) == ReferenceStoredZIPArchive.encode(input))
        }
        #expect(try StoredZIPArchive.encode(probeInput).count == 4332)
    }

    @Test func failsLikeTheMarkdownEngineWriter() throws {
        let cases: [[(name: String, data: Data)]] = [
            [], [("", Data())], [("../x", Data())], [("a//b", Data())], [("ä", Data())], [("a b", Data())],
            [("A", Data()), ("a", Data())], [(String(repeating: "x", count: 256), Data())],
        ]
        for input in cases {
            #expect(throws: (any Error).self) { try ReferenceStoredZIPArchive.encode(input) }
            #expect(throws: StoredZIPArchive.Failure.self) { try StoredZIPArchive.encode(input) }
        }
        let big = [("big.bin", Data(count: 1000))]
        #expect(throws: StoredZIPArchive.Failure.tooLarge) { try StoredZIPArchive.encode(big, maximumBytes: 1000) }
        #expect(try StoredZIPArchive.encode(big, maximumBytes: 1000 + 76 + 14 + 22).count == 1112)
    }

    @Test func acceptsAnExplicitNameProfile() throws {
        let input = [("Kapitel/Übersicht.md", Data("x".utf8))]
        #expect(throws: StoredZIPArchive.Failure.invalidEntry("Kapitel/Übersicht.md")) {
            try StoredZIPArchive.encode(input)
        }
        let archive = try StoredZIPArchive.encode(input, names: .portable, maximumBytes: 1 << 20)
        #expect(try ZIPReader(data: archive).entries.map(\.path) == ["Kapitel/Übersicht.md"])
    }

    @Test func equalInputGivesEqualBytes() throws {
        let entries: [ZIPWriter.Entry] = [
            .file("mimetype", Data("application/vnd.oasis.opendocument.text".utf8)),
            .directory("META-INF"),
            .file("META-INF/manifest.xml", Data("<manifest/>".utf8), modified: Date()),
        ]
        let first = try ZIPWriter.write(entries)
        let second = try ZIPWriter.write(entries)
        #expect(first == second)
        let reader = try ZIPReader(data: first)
        #expect(reader.entries.map(\.path) == ["mimetype", "META-INF", "META-INF/manifest.xml"])
        #expect(reader.entries.allSatisfy { $0.modified == .epoch && $0.method == .stored })
        // The first local header carries the name directly, with no extra field.
        #expect(first[26] == 8 && first[28] == 0)
        #expect(first.subdata(in: 30..<38) == Data("mimetype".utf8))
    }

    @Test func readsBackWhatItWrote() throws {
        let archive = try StoredZIPArchive.encode(probeInput)
        let reader = try ZIPReader(data: archive)
        #expect(reader.entries.map(\.path) == probeInput.map(\.name))
        #expect(try reader.entries.map { try reader.data(for: $0) } == probeInput.map(\.data))
    }

    @Test func refusesDeflateWithoutACompressor() {
        #expect(throws: ZIPError.self) { try ZIPWriter.write([.file("a", Data("x".utf8), method: .deflate)]) }
    }

    @Test(arguments: ["../a", "/a", "a\\b", "a/./b", "C:x", "a\u{0}b", "", "a/"])
    func portableNamesRefuseUnsafePaths(name: String) {
        #expect(throws: ZIPError.self) { try ZIPWriter.write([.file(name, Data())]) }
    }

    @Test func portableNamesRefuseCollisions() {
        for pair in [("Read.me", "read.ME"), ("Caf\u{E9}", "Cafe\u{301}"), ("a", "a/b")] {
            #expect(throws: ZIPError.self) {
                try ZIPWriter.write([.file(pair.0, Data()), .file(pair.1, Data())])
            }
        }
        #expect(throws: ZIPError.self) { try ZIPWriter.write([.file("a", Data()), .directory("a")]) }
        #expect(throws: Never.self) { try ZIPWriter.write([.directory("a"), .file("a/b", Data())]) }
    }
}
