import Foundation
import Testing
import ZIPDeflate
import ZIPFormat
import ZIPTestSupport

/// Runs only from Scripts/interop.sh, which sets ZIP_INTEROP_DIR and checks
/// the results with Python's zipfile and Info-ZIP.
private let interopRoot = ProcessInfo.processInfo.environment["ZIP_INTEROP_DIR"].map { URL(fileURLWithPath: $0) }

/// Checks every entry without keeping its bytes.
private struct ZIPCountingSink: ZIPEntrySink {
    var count = 0
    mutating func write(_ bytes: UnsafeRawBufferPointer) throws { count += bytes.count }
}

@Suite("Interoperability", .enabled(if: interopRoot != nil))
struct InteropTests {
    @Test func readsArchivesOfOtherTools() throws {
        let folder = try #require(interopRoot).appendingPathComponent("foreign")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".zip") }
        #expect(!names.isEmpty)
        for name in names.sorted() {
            let url = folder.appendingPathComponent(name)
            let manifest =
                try JSONSerialization.jsonObject(
                    with: Data(contentsOf: url.deletingPathExtension().appendingPathExtension("json")))
                as! [String: Any]
            // Only ZIP64 archives get the ZIP64 profile, so the others prove they don't need it.
            let profile =
                name.contains("zip64")
                ? ZIPReadProfile(limits: .zip64Archives, inflater: { try ZlibInflater() }, zip64: true)
                : .storeAndDeflate
            let reader = try ZIPReader(ZIPFileSource(url: url), profile: profile)
            try checkGrowingRead(url, profile: profile, entries: reader.entries.count, name: name)
            if let count = manifest["__count__"] as? Int {
                #expect(reader.entries.count == count, "\(name)")
                for entry in reader.entries {
                    var sink = ZIPCountingSink()
                    try reader.extract(entry, to: &sink)
                    if let base64 = manifest[entry.path] as? String {
                        #expect(try reader.data(for: entry) == Data(base64Encoded: base64), "\(name): \(entry.path)")
                    }
                }
                continue
            }
            var seen: [String: Data?] = [:]
            for entry in reader.entries {
                seen[entry.kind == .directory ? entry.path + "/" : entry.path] =
                    entry.kind == .directory ? nil : try reader.data(for: entry)
            }
            #expect(Set(seen.keys) == Set(manifest.keys), "\(name)")
            for (path, value) in manifest {
                if let base64 = value as? String {
                    #expect(seen[path] == Data(base64Encoded: base64), "\(name): \(path)")
                }
            }
        }
    }

    @Test func writesArchivesForOtherTools() throws {
        let folder = try #require(interopRoot).appendingPathComponent("swift")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = Data(String(repeating: "Swift-ZIP interop äöü\n", count: 300).utf8)
        func save(_ name: String, _ archive: Data, _ entries: [(String, Data)]) throws {
            try archive.write(to: folder.appendingPathComponent(name + ".zip"))
            var json = "{"
            json += entries.map { "\"\($0.0)\": \"\($0.1.base64EncodedString())\"" }.joined(separator: ", ")
            json += "}"
            try Data(json.utf8).write(to: folder.appendingPathComponent(name + ".json"))
        }
        let stored = [
            ("mimetype", Data("application/epub+zip".utf8)), ("pages/one.txt", Data(repeating: 65, count: 4096)),
        ]
        try save("stored-deterministic", try StoredZIPArchive.encode(stored), stored)

        let mixed: [ZIPWriter.Entry] = [
            .file("mimetype", Data("application/epub+zip".utf8)),
            .file("Kapitel/Übersicht.txt", text, method: .smallest),
            .file("leer.txt", Data(), method: .smallest),
        ]
        try save(
            "store-and-deflate", try ZIPWriter.write(mixed, options: .storeAndDeflate),
            mixed.map { ($0.name, $0.data) })

        let facade: [ZipArchive.Entry] = [
            .file("main.typ", text), .directory("bilder"), .file("bilder/leer.txt", Data()),
        ]
        try save(
            "ziparchive-facade", try ZipArchive.write(facade),
            facade.map { ($0.isDirectory ? $0.path + "/" : $0.path, $0.data) })

        let noise = PatternSource(count: 200_000, seed: 9)
        try save(
            "stream-files",
            try streamed(folder, "stream-files") { writer in
                try writer.add(.file("mimetype", Data("application/epub+zip".utf8)))
                try writer.addFile("OEBPS/text.xhtml", from: ZIPDataSource(text), method: .deflate)
                try writer.addFile("OEBPS/noise.bin", from: noise)
            },
            [
                ("mimetype", Data("application/epub+zip".utf8)), ("OEBPS/text.xhtml", text),
                ("OEBPS/noise.bin", noise.bytes),
            ])

        var many = ZIPWriter.Options.storeAndDeflate
        many.zip64 = .whenNeeded
        let names = (0..<70_000).map { "teile/\($0).txt" }
        try save(
            "stream-zip64-many",
            try streamed(folder, "stream-zip64-many", options: many) { writer in
                for name in names { try writer.add(.file(name, Data(name.utf8))) }
            },
            names.map { ($0, Data($0.utf8)) })
    }

    /// Writes past 4 GiB: a stored and a Deflate entry of 4.25 GiB each and a
    /// small entry behind them, so sizes and offsets need ZIP64.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZIP_INTEROP_LARGE"] != nil))
    func writesLargeArchivesForOtherTools() throws {
        let folder = try #require(interopRoot).appendingPathComponent("swift")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let size: UInt64 = 0x1_1000_0000
        let noise = PatternSource(count: size, seed: 11)
        var options = ZIPWriter.Options.storeAndDeflate
        options.zip64 = .whenNeeded
        options.maximumBytes = .max
        _ = try streamed(folder, "stream-zip64-large", options: options) { writer in
            try writer.addFile("noise.bin", from: noise)
            try writer.addFile("zeros.bin", from: ZeroSource(count: size), method: .deflate)
            try writer.add(.file("last.txt", Data("after 8 GiB".utf8)))
        }
        var crc = CRC32()
        var offset: UInt64 = 0
        while offset < size {
            let piece = try noise.read(at: offset, length: 1 << 20)
            crc.update(piece)
            offset += UInt64(piece.count)
        }
        var zeros = CRC32()
        let block = Data(count: 1 << 20)
        for _ in 0..<(size >> 20) { zeros.update(block) }
        let json = """
            {"noise.bin": {"size": \(size), "crc": \(crc.value)}, \
            "zeros.bin": {"size": \(size), "crc": \(zeros.value)}, \
            "last.txt": "\(Data("after 8 GiB".utf8).base64EncodedString())"}
            """
        try Data(json.utf8).write(to: folder.appendingPathComponent("stream-zip64-large.json"))
    }
}

/// Writes an archive with ``ZIPStreamWriter`` straight to a file and returns
/// its bytes for small archives, or nothing for large ones.
private func streamed(
    _ folder: URL, _ name: String, options: ZIPWriter.Options = .storeAndDeflate,
    _ body: (ZIPStreamWriter) throws -> Void
) throws -> Data {
    let url = folder.appendingPathComponent(name + ".zip")
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    let writer = ZIPStreamWriter(to: ZIPFileOutput(handle), options: options)
    try body(writer)
    let size = try writer.finish()
    return size < 1 << 30 ? try Data(contentsOf: url) : Data()
}

/// Zeros of any length.
private struct ZeroSource: ZIPByteSource {
    let count: UInt64
    func read(at offset: UInt64, length: Int) throws -> Data {
        Data(count: Int(min(UInt64(length), count - min(offset, count))))
    }
}

/// Reads a foreign archive front to back in three growing steps, as a
/// download would arrive, and expects the same entries as the full reader.
/// Stored entries with a data descriptor can only be refused.
private func checkGrowingRead(_ url: URL, profile: ZIPReadProfile, entries: Int, name: String) throws {
    let full = try ZIPFileSource(url: url)
    guard full.count < 1 << 30 else { return }
    let data = try Data(contentsOf: url)
    let growing = try ZIPGrowingReader(profile: profile)
    do {
        for cut in [data.count / 3, 2 * data.count / 3] { try growing.read(ZIPDataSource(data.prefix(cut))) }
        let stop = try growing.read(full)
        guard case .centralDirectory = stop else {
            Issue.record("\(name): growing read stopped at \(stop)")
            return
        }
        #expect(growing.checkpoint.entries == entries, "\(name)")
    } catch let error as ZIPError where error.kind == .unsupported {
        #expect(error.detail.contains("data descriptor"), "\(name): \(error)")
    }
}
