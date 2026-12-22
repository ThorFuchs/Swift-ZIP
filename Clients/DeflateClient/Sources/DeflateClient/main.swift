import Foundation
import ZIPDeflate

let text = Data(String(repeating: "= Kapitel\n", count: 2_000).utf8)
let entries: [ZipArchive.Entry] = [
    .file("main.typ", text), .file("leer.typ", Data()), .directory("bilder"),
]
let archive = try ZipArchive.write(entries)
precondition(archive.count < text.count / 10, "Deflate did not compress")
let read = try ZipArchive.read(archive)
precondition(read.map(\.path) == entries.map(\.path) && read.map(\.data) == entries.map(\.data))

var damaged = archive
damaged[damaged.startIndex + 60] ^= 0xFF
do {
    _ = try ZipArchive.read(damaged)
    preconditionFailure("a damaged archive was read")
} catch is ZipArchive.Error {}
print("DeflateClient: \(read.count) entries, \(text.count) bytes in \(archive.count)")
