import Foundation
import Testing
import ZIPFormat
import ZIPTestSupport

private func kind(_ data: Data, profile: ZIPReadProfile = .stored) -> ZIPError.Kind? {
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

private func archive(_ entries: [RawEntry], _ change: (inout RawArchive) -> Void = { _ in }) -> Data {
    var raw = RawArchive(entries)
    change(&raw)
    return raw.build()
}

private let hello = RawEntry("hello.txt", Data("Hello".utf8))

@Suite("Reader structure checks")
struct ReaderStructureTests {
    @Test func readsAPlainArchive() throws {
        let reader = try ZIPReader(data: archive([hello, RawEntry("docs/", Data())]))
        #expect(reader.entries.map(\.path) == ["hello.txt", "docs"])
        #expect(reader.entries.map(\.kind) == [.file, .directory])
        #expect(try reader.data(for: reader.entries[0]) == Data("Hello".utf8))
    }

    @Test func refusesWhatIsNotAnArchive() {
        #expect(kind(Data()) == .corrupt)
        #expect(kind(Data("not a zip at all, but long enough".utf8)) == .corrupt)
        #expect(kind(archive([hello]).prefix(40)) == .corrupt)
    }

    @Test func checksTheEndRecord() {
        // A comment whose length doesn't reach the end of the file.
        var trailing = archive([hello])
        trailing.append(contentsOf: [1, 2, 3])
        #expect(kind(trailing) == .corrupt)
        #expect(kind(archive([hello]) { $0.comment = Data("comment".utf8) }) == nil)
        #expect(kind(archive([hello]) { $0.directorySize = 10 }) == .corrupt)
        #expect(kind(archive([hello]) { $0.entryCount = 2 }) == .corrupt)
        #expect(kind(archive([hello, hello]) { $0.entryCount = 1 }) == .corrupt)
        #expect(kind(archive([hello]) { $0.gap = Data(count: 4) }) == nil)
    }

    @Test func refusesZIP64() {
        #expect(kind(archive([hello]) { $0.zip64Locator = true }) == .unsupported)
        #expect(kind(archive([hello]) { $0.entryCount = 0xFFFF }) == .unsupported)
        #expect(kind(archive([hello]) { $0.directoryOffset = 0xFFFF_FFFF }) == .unsupported)
        var sentinel = hello
        sentinel.size = 0xFFFF_FFFF
        #expect(kind(archive([sentinel])) == .unsupported)
        var extra = hello
        extra.centralExtra = extraField(1, Data(count: 8))
        #expect(kind(archive([extra])) == .unsupported)
        var localExtra = hello
        localExtra.localExtra = extraField(1, Data(count: 16))
        #expect(kind(archive([localExtra])) == .unsupported)
    }

    @Test func refusesMultiPartArchives() {
        #expect(kind(archive([hello]) { $0.disk = 1 }) == .unsupported)
        #expect(kind(archive([hello]) { $0.entriesOnDisk = 0 }) == .unsupported)
        var spanned = Data()
        spanned.le32(0x0807_4b50)
        #expect(kind(archive([hello]) { $0.prefix = spanned }) == .unsupported)
        var second = hello
        second.diskStart = 1
        #expect(kind(archive([second])) == .unsupported)
    }

    @Test func refusesEncryption() {
        for flag: UInt16 in [0x0001, 0x0040, 0x2000] {
            var entry = hello
            entry.flags |= flag
            #expect(kind(archive([entry])) == .unsupported)
        }
        var aes = hello
        aes.centralExtra = extraField(0x9901, Data(count: 7))
        #expect(kind(archive([aes])) == .unsupported)
        var localOnly = hello
        localOnly.localFlags = 0x0801
        #expect(kind(archive([localOnly])) == .unsupported)
    }

    @Test func refusesOtherMethodsAndFlags() {
        for method: UInt16 in [1, 9, 12, 14, 93, 95, 99] {
            var entry = hello
            entry.method = method
            #expect(kind(archive([entry])) == .unsupported)
        }
        // Deflate needs ZIPDeflate.
        var deflated = hello
        deflated.method = 8
        #expect(kind(archive([deflated])) == .unsupported)
        var patched = hello
        patched.flags |= 0x0020
        #expect(kind(archive([patched])) == .unsupported)
        var newer = hello
        newer.versionNeeded = 63
        #expect(kind(archive([newer])) == .unsupported)
    }

    @Test func checksLocalHeadersAgainstTheDirectory() {
        var renamed = hello
        renamed.localName = Array("other.txt".utf8)
        #expect(kind(archive([renamed])) == .corrupt)
        var method = hello
        method.localMethod = 8
        #expect(kind(archive([method])) == .corrupt)
        var crc = hello
        crc.localCRC = 1
        #expect(kind(archive([crc])) == .corrupt)
        var size = hello
        size.localSize = 4
        #expect(kind(archive([size])) == .corrupt)
        #expect(kind(archive([hello]) { $0.localOffsets[0] = 3 }) == .corrupt)
        #expect(kind(archive([hello]) { $0.localOffsets[0] = 0xFFFF_0000 }) == .corrupt)
        var badExtra = hello
        badExtra.localExtra = Data([1, 0, 9, 0])
        #expect(kind(archive([badExtra])) == .corrupt)
    }

    @Test func checksDataDescriptors() throws {
        for descriptor: RawEntry.Descriptor in [.signed, .unsigned] {
            var entry = hello
            entry.descriptor = descriptor
            #expect(kind(archive([entry, RawEntry("b.txt", Data("b".utf8))])) == nil)
        }
        var wrong = hello
        wrong.descriptor = .wrong
        #expect(kind(archive([wrong])) == .corrupt)
    }

    @Test func checksStoredSizesAndContents() {
        var sizes = hello
        sizes.size = 4
        #expect(kind(archive([sizes])) == .corrupt)
        var crc = hello
        crc.crc = 0x1234_5678
        #expect(kind(archive([crc])) == .checksumMismatch)
        var damaged = archive([hello])
        damaged[30 + 9 + 1] ^= 0xFF
        #expect(kind(damaged) == .checksumMismatch)
        var folder = RawEntry("docs/", Data("x".utf8))
        folder.contents = Data("x".utf8)
        #expect(kind(archive([folder])) == .corrupt)
    }

    @Test func refusesOverlappingEntries() throws {
        // The first entry's stored bytes are the whole second entry: the
        // overlap technique behind non-recursive zip bombs.
        let inner = RawEntry("inner.txt", Data("payload".utf8))
        let outer = RawEntry("outer.bin", inner.localRecord())
        // The second local header is reached inside the first entry's data;
        // its own copy after that stays unused.
        var raw = RawArchive([outer, inner])
        raw.localOffsets[1] = 30 + 9
        let built = raw.build()
        #expect(kind(built) == .corrupt)
        do {
            _ = try ZIPReader(data: built)
        } catch let error as ZIPError {
            #expect(error.detail == "entries overlap")
        }
    }

    @Test func checksCancellation() async throws {
        let big = RawEntry("big.bin", Data(count: 300_000))
        let reader = try ZIPReader(data: archive([big]))
        let entry = reader.entries[0]
        let task = Task {
            var sink = RecordingSink(keepsData: false) { chunks in
                if chunks == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            do {
                try reader.extract(entry, to: &sink)
                return (sink, nil as (any Error)?)
            } catch {
                return (sink, error)
            }
        }
        let (sink, error) = await task.value
        #expect(error is CancellationError)
        #expect(sink.aborted && !sink.finished)
        #expect(sink.chunks == 1)
    }

    @Test func streamsInBoundedChunks() throws {
        let entry = RawEntry("big.bin", Data(repeating: 7, count: 1_000_000))
        let reader = try ZIPReader(data: archive([entry]))
        var sink = RecordingSink()
        try reader.extract(reader.entries[0], to: &sink)
        #expect(sink.finished && !sink.aborted)
        #expect(sink.largestChunk <= 65_536 && sink.chunks >= 16)
        #expect(sink.data == entry.payload)
    }

    @Test func readsFilesWithoutLoadingThem() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: url) }
        let entry = RawEntry("big.bin", Data(repeating: 9, count: 3_000_000))
        try archive([hello, entry]).write(to: url)
        let reader = try ZIPReader(ZIPFileSource(url: url))
        var sink = RecordingSink(keepsData: false)
        try reader.extract(reader.entries[1], to: &sink)
        #expect(sink.finished && sink.largestChunk <= 65_536)
        #expect(try reader.data(for: reader.entries[0]) == Data("Hello".utf8))
    }
}

@Suite("Reader name checks")
struct ReaderNameTests {
    @Test(arguments: ["../x", "a/../../x", "/etc/passwd", "a\\b", "C:x", "a//b", "./a", "a\u{1}b", "a/."])
    func portableRuleRefusesUnsafeNames(name: String) {
        #expect(kind(archive([RawEntry(name, Data())])) == .unsafePath)
    }

    @Test(arguments: ["../x", "a/../../x", "/etc/passwd", "C:\\x", "..\\x", "a\u{0}b"])
    func normalizingRuleStillRefusesEscapes(name: String) {
        #expect(kind(archive([RawEntry(name, Data())]), profile: ZIPReadProfile(paths: .normalizing)) == .unsafePath)
    }

    @Test func normalizingRuleCleansUp() throws {
        let profile = ZIPReadProfile(paths: .normalizing)
        let reader = try ZIPReader(
            data: archive([RawEntry("./a//b\\c.txt", Data()), RawEntry("./", Data())]), profile: profile)
        #expect(reader.entries.map(\.path) == ["a/b/c.txt"])
        #expect(reader.entries[0].name == "./a//b\\c.txt")
    }

    @Test func findsCollisions() {
        let pairs = [
            ("a.txt", "a.txt"), ("README", "readme"), ("Caf\u{E9}", "Cafe\u{301}"), ("a", "a/b"), ("a/b", "a"),
        ]
        for (first, second) in pairs {
            #expect(kind(archive([RawEntry(first, Data()), RawEntry(second, Data())])) == .collision)
        }
        #expect(kind(archive([RawEntry("a/", Data()), RawEntry("a", Data())])) == .collision)
        #expect(kind(archive([RawEntry("a/", Data()), RawEntry("a/", Data()), RawEntry("a/b", Data())])) == nil)
        let exact = ZIPReadProfile(collisions: .exact)
        #expect(kind(archive([RawEntry("README", Data()), RawEntry("readme", Data())]), profile: exact) == nil)
    }

    @Test func decodesLegacyNames() throws {
        // 0x81 is "ü" in code page 437 and not valid UTF-8 on its own.
        var legacy = RawEntry(rawName: Array("M".utf8) + [0x81] + Array("ll.txt".utf8), Data())
        legacy.flags = 0
        // The Info-ZIP Unicode path field wins when its CRC matches the stored name.
        var unicode = RawEntry(rawName: Array("Gr".utf8) + [0x94] + Array("sse.txt".utf8), Data())
        unicode.flags = 0
        var payload = Data([1])
        payload.le32(CRC32.checksum(Data(unicode.name)))
        payload.append(Data("Größe.txt".utf8))
        unicode.centralExtra = extraField(0x7075, payload)
        unicode.localExtra = unicode.centralExtra
        // macOS writes UTF-8 without the flag.
        var unflagged = RawEntry("Übersicht.txt", Data())
        unflagged.flags = 0
        let reader = try ZIPReader(data: archive([legacy, unicode, unflagged]))
        #expect(reader.entries.map(\.path) == ["Müll.txt", "Größe.txt", "Übersicht.txt"])
        var invalid = RawEntry(rawName: [0x61, 0xFF], Data())
        invalid.flags = 0x0800
        #expect(kind(archive([invalid])) == .corrupt)
    }

    @Test func reportsSymbolicLinks() throws {
        var link = RawEntry("link", Data("/etc/passwd".utf8))
        link.madeBy = 3 << 8 | 20
        link.external = 0o120777 << 16
        let reader = try ZIPReader(data: archive([link]))
        #expect(reader.entries[0].kind == .symbolicLink)
        #expect(reader.entries[0].unixMode == 0o120777)
    }

    @Test func enforcesLimits() {
        let small = ZIPLimits(maximumEntries: 2, maximumEntryBytes: 100, maximumTotalBytes: 150, maximumRatio: 10)
        let profile = ZIPReadProfile(limits: small)
        let three = (0..<3).map { RawEntry("\($0)", Data()) }
        #expect(kind(archive(three), profile: profile) == .limitExceeded)
        #expect(kind(archive([RawEntry("a", Data(count: 101))]), profile: profile) == .limitExceeded)
        #expect(
            kind(archive([RawEntry("a", Data(count: 80)), RawEntry("b", Data(count: 80))]), profile: profile)
                == .limitExceeded)
        var deep = ZIPLimits.documents
        deep.maximumPathDepth = 3
        #expect(kind(archive([RawEntry("a/b/c/d", Data())]), profile: ZIPReadProfile(limits: deep)) == .limitExceeded)
    }

    @Test func checksFeaturesOfTheLocalHeaderToo() throws {
        func kind(_ change: (inout RawEntry) -> Void) -> ZIPError.Kind? {
            var entry = RawEntry("a.txt", Data("text".utf8))
            change(&entry)
            do {
                _ = try ZIPReader(data: RawArchive([entry]).build())
                return nil
            } catch { return (error as? ZIPError)?.kind }
        }
        #expect(kind { _ in } == nil)
        #expect(kind { $0.localFlags = 0x0800 | 0x0020 } == .unsupported)
        #expect(kind { $0.localVersionNeeded = 63 } == .unsupported)
        for type: UInt32 in [0o010000, 0o020000, 0o060000, 0o140000] {
            #expect(
                kind {
                    $0.madeBy = 3 << 8 | 20
                    $0.external = (type | 0o644) << 16
                } == .unsupported)
        }
    }

    @Test func tellsWhereLocalHeadersStart() throws {
        let first = RawEntry("a.txt", Data("text".utf8))
        let archive = RawArchive([first, RawEntry("b.txt", Data())]).build()
        let offsets = try ZIPReader(data: archive).entries.map(\.localHeaderOffset)
        #expect(offsets == [0, UInt64(first.localRecord().count)])
    }
}
