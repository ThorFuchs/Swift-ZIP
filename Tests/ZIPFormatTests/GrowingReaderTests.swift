import Foundation
import Testing
import ZIPFormat
import ZIPTestSupport

/// Collects what a growing read delivers.
private final class Collector: @unchecked Sendable {
    var finished: [String: Data] = [:]
    var aborted = 0

    func sink(for entry: ZIPLocalEntry) -> any ZIPEntrySink { Sink(path: entry.path, collector: self) }

    struct Sink: ZIPEntrySink {
        let path: String
        let collector: Collector
        var data = Data()
        mutating func write(_ bytes: UnsafeRawBufferPointer) throws { data.append(contentsOf: bytes) }
        mutating func finish() throws { collector.finished[path] = data }
        mutating func abort() { collector.aborted += 1 }
    }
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

@Suite("Growing archives")
struct GrowingReaderTests {
    let entries: [ZIPWriter.Entry] = [
        .file("mimetype", Data("application/epub+zip".utf8)), .directory("OEBPS"),
        .file("OEBPS/a.txt", PatternSource(count: 150_000, seed: 2).bytes), .file("OEBPS/leer.txt", Data()),
    ]

    @Test func readsEntriesAsTheyArrive() throws {
        let archive = try ZIPWriter.write(entries)
        let growing = try ZIPGrowingReader()
        let collector = Collector()
        var stops: [ZIPGrowingReader.Stop] = []
        for length in stride(from: 0, through: archive.count, by: 997) + [archive.count] {
            let stop = try growing.read(ZIPDataSource(archive.prefix(length)), into: collector.sink)
            stops.append(stop)
        }
        let reader = try ZIPReader(data: archive)
        // The end record names where the central directory starts.
        let end = archive.suffix(22)
        let directory = end.dropFirst(16).prefix(4).enumerated().reduce(UInt64(0)) {
            $0 | UInt64($1.element) << (8 * $1.offset)
        }
        #expect(stops.last == .centralDirectory(at: directory))
        #expect(growing.checkpoint.entries == 4)
        #expect(growing.checkpoint.paths == ["mimetype", "OEBPS/", "OEBPS/a.txt", "OEBPS/leer.txt"])
        for entry in reader.entries where entry.kind == .file {
            let expected = try reader.data(for: entry)
            #expect(collector.finished[entry.path] == expected, "\(entry.path)")
        }
        // Stored entries with known sizes wait until they are complete.
        #expect(collector.aborted == 0)
    }

    @Test func continuesFromASavedCheckpoint() throws {
        let archive = try ZIPWriter.write(entries)
        let first = try ZIPGrowingReader()
        let half = try first.read(ZIPDataSource(archive.prefix(100_000)))
        #expect(half == .needsMoreBytes(at: first.checkpoint.offset))
        let saved = try JSONEncoder().encode(first.checkpoint)
        let checkpoint = try JSONDecoder().decode(ZIPGrowingReader.Checkpoint.self, from: saved)
        let second = try ZIPGrowingReader(checkpoint: checkpoint)
        let collector = Collector()
        guard case .centralDirectory = try second.read(ZIPDataSource(archive), into: collector.sink) else {
            Issue.record("expected the central directory")
            return
        }
        #expect(Set(collector.finished.keys) == ["OEBPS/a.txt", "OEBPS/leer.txt"])
        #expect(second.checkpoint.entries == 4)
    }

    @Test func checksCollisionsAcrossCheckpoints() throws {
        let checkpoint = ZIPGrowingReader.Checkpoint(offset: 0, entries: 1, unpackedBytes: 0, paths: ["Mimetype"])
        let growing = try ZIPGrowingReader(checkpoint: checkpoint)
        let archive = try ZIPWriter.write([.file("mimetype", Data())])
        #expect(errorKind { try growing.read(ZIPDataSource(archive)) } == .collision)
    }

    @Test func refusesWhatItCannotReadAhead() {
        var stored = RawEntry("a.txt", Data("text".utf8))
        stored.descriptor = .signed
        #expect(errorKind { try ZIPGrowingReader().read(ZIPDataSource(RawArchive([stored]).build())) } == .unsupported)

        var encrypted = RawEntry("a.txt", Data("text".utf8))
        encrypted.flags |= 1
        #expect(
            errorKind { try ZIPGrowingReader().read(ZIPDataSource(RawArchive([encrypted]).build())) } == .unsupported)

        var deflate = RawEntry("a.txt", Data("text".utf8))
        deflate.method = 8
        #expect(errorKind { try ZIPGrowingReader().read(ZIPDataSource(RawArchive([deflate]).build())) } == .unsupported)

        var wide = RawEntry("a.txt", Data("text".utf8))
        wide.zip64 = true
        #expect(errorKind { try ZIPGrowingReader().read(ZIPDataSource(RawArchive([wide]).build())) } == .unsupported)
        let zip64 = ZIPReadProfile(limits: .zip64Archives, zip64: true)
        #expect(
            errorKind { try ZIPGrowingReader(profile: zip64).read(ZIPDataSource(RawArchive([wide]).build())) } == nil)
    }

    @Test func readsAStoredEntryWithADescriptorWhenItsSizeIsKnown() throws {
        for descriptor in [RawEntry.Descriptor.signed, .unsigned] {
            var stored = RawEntry("a.txt", Data("text".utf8))
            stored.descriptor = descriptor
            stored.localCompressedSize = 4
            let growing = try ZIPGrowingReader()
            let collector = Collector()
            try growing.read(ZIPDataSource(RawArchive([stored, RawEntry("b", Data())]).build()), into: collector.sink)
            #expect(collector.finished == ["a.txt": Data("text".utf8), "b": Data()])
        }
        var wrong = RawEntry("a.txt", Data("text".utf8))
        wrong.descriptor = .wrong
        wrong.localCompressedSize = 4
        #expect(errorKind { try ZIPGrowingReader().read(ZIPDataSource(RawArchive([wrong]).build())) } == .corrupt)
    }

    @Test func readsADescriptorWhoseCRCEqualsTheSignature() throws {
        // CRC-32 of these bytes is 0x08074b50.
        for descriptor in [RawEntry.Descriptor.signed, .unsigned] {
            var stored = RawEntry("a.bin", Data([172, 10, 122, 213]))
            stored.descriptor = descriptor
            stored.localCompressedSize = 4
            let archive = RawArchive([stored]).build()
            #expect(CRC32.checksum(stored.payload) == 0x0807_4b50)
            #expect(try ZIPReader(data: archive).entries.count == 1)
            for cut in 0...stored.localRecord().count {
                let growing = try ZIPGrowingReader()
                let stop = try growing.read(ZIPDataSource(archive.prefix(cut)))
                #expect(stop == .needsMoreBytes(at: growing.checkpoint.offset))
                #expect(growing.checkpoint.entries == (cut == stored.localRecord().count ? 1 : 0))
            }
        }
    }

    @Test func survivesSizesPastTheEndOfTheAddressSpace() {
        var entry = RawEntry("a.txt", Data("text".utf8))
        entry.size = .max
        entry.compressedSize = .max
        entry.localExtra = extraField(1, Data(repeating: 0xFF, count: 16))
        let archive = RawArchive([entry]).build()
        let zip64 = ZIPReadProfile(limits: .zip64Archives, zip64: true)
        #expect(errorKind { try ZIPGrowingReader(profile: zip64).read(ZIPDataSource(archive)) } == .corrupt)
    }

    @Test func readsAZIP64FieldWithOnlyTheMarkedSize() throws {
        for marksSize in [true, false] {
            var entry = RawEntry("a.txt", Data("text".utf8))
            if marksSize { entry.localSize = .max } else { entry.localCompressedSize = .max }
            var size = Data()
            size.le64(4)
            entry.localExtra = extraField(1, size)
            let archive = RawArchive([entry]).build()
            let profile = ZIPReadProfile(limits: .zip64Archives, zip64: true)
            let growing = try ZIPGrowingReader(profile: profile)
            try growing.read(ZIPDataSource(archive))
            #expect(growing.checkpoint.unpackedBytes == 4)
            #expect(try ZIPReader(data: archive, profile: profile).entries[0].size == 4)
        }
    }

    @Test func leavesCollisionsAndLegacyNamesToTheProfile() throws {
        var profile = ZIPReadProfile(collisions: .unchecked)
        let twins = RawArchive([RawEntry("a", Data()), RawEntry("a", Data())]).build()
        let growing = try ZIPGrowingReader(profile: profile)
        try growing.read(ZIPDataSource(twins))
        #expect(growing.checkpoint.entries == 2 && growing.checkpoint.paths.isEmpty)

        var umlaut = RawEntry("Ü.png", Data())
        umlaut.flags = 0
        let archive = RawArchive([umlaut]).build()
        #expect(try ZIPReader(data: archive, profile: profile).entries[0].path == "Ü.png")
        profile.legacyNames = .codePage437
        #expect(try ZIPReader(data: archive, profile: profile).entries[0].path == "├£.png")
        var names: [String] = []
        try ZIPGrowingReader(profile: profile).read(ZIPDataSource(archive)) { entry in
            names.append(entry.path)
            return nil
        }
        #expect(names == ["├£.png"])
    }

    @Test func refusesDamage() throws {
        var bad = RawEntry("a.txt", Data("text".utf8))
        bad.crc = 1
        #expect(
            errorKind { try ZIPGrowingReader().read(ZIPDataSource(RawArchive([bad]).build())) } == .checksumMismatch)
        #expect(errorKind { try ZIPGrowingReader().read(ZIPDataSource(Data("garbage!".utf8))) } == .corrupt)
        #expect(
            errorKind { try ZIPGrowingReader().read(ZIPDataSource(RawArchive([RawEntry("../a", Data())]).build())) }
                == .unsafePath)
    }

    @Test func keepsToTheLimits() throws {
        var profile = ZIPReadProfile.stored
        profile.limits.maximumEntries = 2
        let archive = try ZIPWriter.write(entries)
        let growing = try ZIPGrowingReader(profile: profile)
        #expect(errorKind { try growing.read(ZIPDataSource(archive)) } == .limitExceeded)
        #expect(growing.checkpoint.entries == 2)
    }

    @Test func readsAnEmptyArchive() throws {
        let archive = try ZIPWriter.write([])
        #expect(try ZIPGrowingReader().read(ZIPDataSource(archive)) == .centralDirectory(at: 0))
        #expect(try ZIPGrowingReader().read(ZIPDataSource(Data())) == .needsMoreBytes(at: 0))
    }
}
