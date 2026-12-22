import Foundation
import ZIPFormat

// Writes a deterministic archive, reads it back and refuses Deflate, all without zlib.
let input: [(name: String, data: Data)] = [
    ("mimetype", Data("application/epub+zip".utf8)), ("OEBPS/z.xhtml", Data("<z/>".utf8)), ("OEBPS/a.txt", Data()),
]
let archive = try StoredZIPArchive.encode(input)
let again = try StoredZIPArchive.encode(input)
precondition(archive == again, "Store output is not deterministic")

let reader = try ZIPReader(data: archive)
precondition(reader.entries.map(\.path) == input.map(\.name), "entry order changed")
for (entry, expected) in zip(reader.entries, input) {
    let data = try reader.data(for: entry)
    precondition(data == expected.data, "contents of \(entry.path) changed")
}

do {
    _ = try ZIPWriter.write([.file("a", Data("a".utf8), method: .deflate)])
    preconditionFailure("ZIPFormat alone must refuse Deflate")
} catch let error as ZIPError {
    precondition(error.kind == .invalidEntry)
}
print("FormatClient: \(reader.entries.count) stored entries, \(archive.count) bytes")
