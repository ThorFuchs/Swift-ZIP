import Foundation
import Testing
import ZIPDeflate
import ZIPFormat

/// A fixed-seed generator, so a failure can be reproduced.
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

@Suite("Damaged archives")
struct MutationTests {
    /// Every damaged variant either reads with matching CRC-32s or throws:
    /// no trap, no hang, never more bytes than the directory declared.
    @Test func damagedArchivesNeverTrap() throws {
        let archive = try ZIPWriter.write(
            [
                .file("mimetype", Data("application/epub+zip".utf8)),
                .directory("OEBPS"),
                .file("OEBPS/text.xhtml", Data(String(repeating: "<p>Absatz</p>\n", count: 80).utf8), method: .deflate),
                .file("OEBPS/leer.txt", Data()),
            ], options: .storeAndDeflate)
        var generator = SplitMix64(state: 0x5A1F)
        var readable = 0
        for round in 0..<4000 {
            var damaged = archive
            for _ in 0..<(1 + round % 4) {
                let index = Int.random(in: 0..<damaged.count, using: &generator)
                switch round % 3 {
                case 0: damaged[index] ^= UInt8.random(in: 1...255, using: &generator)
                case 1: damaged[index] = [0x00, 0xFF, 0x50, 0x4B][Int.random(in: 0..<4, using: &generator)]
                default: damaged = damaged.prefix(index) + damaged.suffix(from: min(index + 1, damaged.count))
                }
            }
            do {
                let reader = try ZIPReader(data: damaged, profile: ZipArchive.profile())
                for entry in reader.entries {
                    let data = try reader.data(for: entry)
                    #expect(UInt64(data.count) == entry.size && CRC32.checksum(data) == entry.crc32)
                }
                readable += 1
            } catch is ZIPError {
            }
        }
        // Damage in names or dates can still leave a valid archive.
        #expect(readable < 4000)
    }
}
