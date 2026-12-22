// swift-tools-version: 6.0
import PackageDescription

// A host that links ZIPDeflate: the ZipArchive facade and streaming Deflate.
let package = Package(
    name: "DeflateClient",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "Swift-ZIP", path: "../..")],
    targets: [
        .executableTarget(name: "DeflateClient", dependencies: [.product(name: "ZIPDeflate", package: "Swift-ZIP")])
    ],
    swiftLanguageModes: [.v6]
)
