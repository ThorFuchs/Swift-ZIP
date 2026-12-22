import Foundation
import Testing
import ZIPFormat
import ZIPTestSupport

/// Bytes and limits that published versions keep.
@Suite("Format contract")
struct FormatContractTests {
    /// Written field by field with Python's `struct`, not with Swift-ZIP: `mimetype`, the folder
    /// `b`, `b/z.txt` and the empty `b/a.txt`, in that order.
    private static let expected = Data(
        base64Encoded: """
            UEsDBBQAAAgAAAAAIQBvYassFAAAABQAAAAIAAAAbWltZXR5cGVhcHBsaWNhdGlvbi9lcHViK3ppcFBLAwQUAAAIAAAAACEAAAAA
            AAAAAAAAAAAAAgAAAGIvUEsDBBQAAAgAAAAAIQCvd9JiAQAAAAEAAAAHAAAAYi96LnR4dHpQSwMEFAAACAAAAAAhAAAAAAAAAAAA
            AAAAAAcAAABiL2EudHh0UEsBAhQAFAAACAAAAAAhAG9hqywUAAAAFAAAAAgAAAAAAAAAAAAAAAAAAAAAAG1pbWV0eXBlUEsBAhQA
            FAAACAAAAAAhAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAOgAAAGIvUEsBAhQAFAAACAAAAAAhAK930mIBAAAAAQAAAAcAAAAA
            AAAAAAAAAAAAWgAAAGIvei50eHRQSwECFAAUAAAIAAAAACEAAAAAAAAAAAAAAAAABwAAAAAAAAAAAAAAAACAAAAAYi9hLnR4dFBL
            BQYAAAAABAAEANAAAAClAAAAAAA=
            """, options: .ignoreUnknownCharacters)!

    @Test func storeOutputKeepsItsBytes() throws {
        let entries: [ZIPWriter.Entry] = [
            .file("mimetype", Data("application/epub+zip".utf8), modified: Date()),
            .directory("b"), .file("b/z.txt", Data("z".utf8)), .file("b/a.txt", Data()),
        ]
        let archive = try ZIPWriter.write(entries)
        #expect(archive == Self.expected)
        let output = ZIPDataOutput()
        let writer = ZIPStreamWriter(to: output)
        for entry in entries { try writer.add(entry) }
        try writer.finish()
        #expect(output.data == Self.expected)
    }

    @Test func anArchiveWithoutEntriesIsOnlyAnEndRecord() throws {
        let archive = try ZIPWriter.write([])
        #expect(archive == Data([0x50, 0x4B, 5, 6]) + Data(count: 18))
        #expect(try ZIPReader(data: archive).entries.isEmpty)
    }

    /// 65 534 entries are the last classic archive; 65 535 is ZIP64's marker.
    @Test(arguments: [65_534, 65_535])
    func zip64StartsAtItsEntryCount(count: Int) throws {
        let needsZIP64 = count == 65_535
        let entries = (0..<count).map { ZIPWriter.Entry.file("\($0)", Data()) }
        var options = ZIPWriter.Options.deterministic
        options.names = .unchecked
        options.zip64 = .whenNeeded
        let archive = try ZIPWriter.write(entries, options: options)
        let locator = archive.suffix(42).prefix(4)
        #expect((locator == Data([0x50, 0x4B, 6, 7])) == needsZIP64)
        let profile = ZIPReadProfile(limits: .zip64Archives, zip64: true)
        #expect(try ZIPReader(data: archive, profile: profile).entries.count == count)

        options.zip64 = .never
        if needsZIP64 {
            #expect(throws: ZIPError.self) { try ZIPWriter.write(entries, options: options) }
        } else {
            #expect(try ZIPWriter.write(entries, options: options) == archive)
        }
    }

    /// 0xFFFFFFFE is the largest classic size; 0xFFFFFFFF marks ZIP64. The writer decides before it reads.
    @Test func zip64StartsAtItsEntrySize() {
        var options = ZIPWriter.Options.deterministic
        options.maximumBytes = .max
        #expect(firstError(size: 0xFFFF_FFFF, options) == .limitExceeded)
        // Allowed by size, but headers push the archive itself past 4 GiB.
        #expect(firstError(size: 0xFFFF_FFFE, options) == .limitExceeded)
        // Small enough: the writer starts and then finds the source empty.
        #expect(firstError(size: 0xFFFF_0000, options) == .io)
        options.zip64 = .whenNeeded
        #expect(firstError(size: 0xFFFF_FFFF, options) == .io)
    }

    private func firstError(size: UInt64, _ options: ZIPWriter.Options) -> ZIPError.Kind? {
        let writer = ZIPStreamWriter(to: ZIPDataOutput(), options: options)
        do {
            try writer.addFile("big.bin", from: PatternSource(count: size, available: 0))
            return nil
        } catch {
            return (error as? ZIPError)?.kind
        }
    }
}
