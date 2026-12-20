import Foundation
import Testing
import ZIPDeflate
import ZIPFormat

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
    }
}
