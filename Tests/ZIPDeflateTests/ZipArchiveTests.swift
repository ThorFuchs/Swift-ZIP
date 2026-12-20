import Foundation
import Testing
import ZIPDeflate

private func text(_ entries: [ZipArchive.Entry], _ path: String) -> String? {
    entries.first { $0.path == path }.map { String(decoding: $0.data, as: UTF8.self) }
}

/// The ZipArchive tests of Swift-DocStudio, run against this package: the
/// facade must keep their behaviour for ProjectArchive and DocumentImport.
@Suite("ZipArchive facade")
struct ZipArchiveTests {
    @Test func roundTripsFilesFoldersAndDates() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let entries: [ZipArchive.Entry] = [
            .file("main.typ", Data("= Hallo Welt\n".utf8), modified: date),
            .file("Kapitel/Übersicht.typ", Data(String(repeating: "Typst ", count: 500).utf8)),
            .file("leer.typ", Data()),
            .directory("bilder"),
        ]
        let read = try ZipArchive.read(ZipArchive.write(entries))
        #expect(read.map(\.path) == ["main.typ", "Kapitel/Übersicht.typ", "leer.typ", "bilder"])
        #expect(read.map(\.isDirectory) == [false, false, false, true])
        #expect(read.map(\.data) == entries.map(\.data))
        let modified = try #require(read[0].modified)
        #expect(abs(modified.timeIntervalSince(date)) <= 2)
    }

    @Test func compressesWhatShrinks() throws {
        let repetitive = Data(String(repeating: "#set page(paper: \"a4\")\n", count: 1000).utf8)
        let archive = try ZipArchive.write([.file("a.typ", repetitive)])
        #expect(archive.count < repetitive.count / 10)
        var random = SystemRandomNumberGenerator()
        let noise = Data((0..<4096).map { _ in UInt8.random(in: 0...255, using: &random) })
        let stored = try ZipArchive.write([.file("noise.bin", noise)])
        #expect(stored.count < noise.count + 200)
        #expect(try ZipArchive.read(stored)[0].data == noise)
    }

    @Test func readsInfoZipArchives() throws {
        let entries = try ZipArchive.read(ZipFixtures.infoZip)
        #expect(entries.filter { !$0.isDirectory }.map(\.path).contains("Thesis/chapters/intro.typ"))
        #expect(text(entries, "Thesis/chapters/intro.typ") == "== Einleitung äöü\n")
        #expect(text(entries, "Thesis/main.typ")?.hasPrefix("#import \"chapters/intro.typ\"") == true)
    }

    @Test func readsStreamedArchivesWithDataDescriptors() throws {
        let entries = try ZipArchive.read(ZipFixtures.pythonStream)
        #expect(entries.map(\.path) == ["Kapitel/Übersicht.typ", "main.typ"])
        #expect(text(entries, "Kapitel/Übersicht.typ") == String(repeating: "= Übersicht\n", count: 10))
    }

    @Test(arguments: ["../evil.typ", "a/../../evil.typ", "/etc/passwd", "C:\\evil.typ", "..\\evil.typ"])
    func rejectsPathsThatLeaveTheArchive(path: String) throws {
        let archive = try ZipArchive.write([.file(path, Data("x".utf8))])
        #expect(throws: ZipArchive.Error.unsafePath(path)) { try ZipArchive.read(archive) }
    }

    @Test func normalizesPaths() throws {
        let archive = try ZipArchive.write([.file("./a//b\\c.typ", Data("x".utf8))])
        #expect(try ZipArchive.read(archive).map(\.path) == ["a/b/c.typ"])
        #expect(try ZipArchive.normalize("./a//b\\c.typ") == "a/b/c.typ")
        #expect(try ZipArchive.normalize("./") == nil)
        #expect(throws: ZipArchive.Error.unsafePath("../x")) { try ZipArchive.normalize("../x") }
    }

    @Test func detectsDamagedContents() throws {
        var archive = try ZipArchive.write([.file("a.txt", Data("abc".utf8))])
        archive[archive.startIndex + 30 + 5] ^= 0xFF
        #expect(throws: ZipArchive.Error.checksumMismatch("a.txt")) { try ZipArchive.read(archive) }
    }

    @Test func rejectsWhatIsNotAnArchive() {
        #expect(throws: ZipArchive.Error.self) { try ZipArchive.read(Data("not a zip".utf8)) }
        #expect(throws: ZipArchive.Error.self) { try ZipArchive.read(Data()) }
        #expect(throws: ZipArchive.Error.self) { try ZipArchive.read(ZipFixtures.infoZip.prefix(200)) }
    }

    @Test func rejectsCollisions() throws {
        let archive = try ZipArchive.write([.file("a.typ", Data("1".utf8)), .file("a.typ/b.typ", Data("2".utf8))])
        #expect(throws: ZipArchive.Error.unsafePath("a.typ/b.typ")) { try ZipArchive.read(archive) }
        let twice = try ZipArchive.write([.file("Main.typ", Data("1".utf8)), .file("main.typ", Data("2".utf8))])
        #expect(throws: ZipArchive.Error.unsafePath("main.typ")) { try ZipArchive.read(twice) }
    }

    @Test func enforcesLimits() throws {
        let many = try ZipArchive.write((0..<5).map { .file("\($0).typ", Data("x".utf8)) })
        let fewEntries = ZipArchive.Limits(maximumEntries: 4, maximumBytes: 1 << 20, maximumRatio: 200)
        #expect(throws: ZipArchive.Error.self) { try ZipArchive.read(many, limits: fewEntries) }

        let big = try ZipArchive.write([.file("big.typ", Data(repeating: 0x20, count: 2 << 20))])
        let fewBytes = ZipArchive.Limits(maximumEntries: 10, maximumBytes: 1 << 20, maximumRatio: 100_000)
        #expect(throws: ZipArchive.Error.self) { try ZipArchive.read(big, limits: fewBytes) }
        // Two MiB of spaces deflate to a few KiB: a ratio far above 200.
        #expect(throws: ZipArchive.Error.self) { try ZipArchive.read(big) }
        let generous = ZipArchive.Limits(maximumEntries: 10, maximumBytes: 1 << 30, maximumRatio: 100_000)
        #expect(try ZipArchive.read(big, limits: generous)[0].data.count == 2 << 20)
    }
}
