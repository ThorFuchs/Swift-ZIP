import Foundation
import Neighbour
import ZIPDeflate

// Both zlib bridges in one program: ZIPDeflate's own and the neighbour's `CZlib`.
let text = Data(String(repeating: "zlib ", count: 1_000).utf8)
let archive = try ZipArchive.write([.file("a.txt", text)])
let read = try ZipArchive.read(archive)
precondition(read.map(\.data) == [text], "round trip changed the contents")
precondition(neighbourChecksum(Data("123456789".utf8)) == 0xCBF4_3926, "the neighbour's zlib is broken")
print("ZlibCollision: ZIPDeflate and a package with its own CZlib work in one program")
