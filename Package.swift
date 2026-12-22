// swift-tools-version: 6.0
import PackageDescription

// Generic ZIP container technology for the document packages.
//
// ZIPFormat reads, checks and writes ZIP containers without zlib. It covers
// the deterministic Store profile used by generated packages and reads
// stored entries. ZIPDeflate adds Deflate through the system zlib and the
// ZipArchive facade that Swift-DocStudio's ProjectArchive used.
let package = Package(
    name: "Swift-ZIP",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9), .visionOS(.v1)],
    products: [
        .library(name: "ZIPFormat", targets: ["ZIPFormat"]),
        .library(name: "ZIPDeflate", targets: ["ZIPDeflate"]),
    ],
    targets: [
        .target(name: "ZIPFormat"),
        .target(name: "ZIPTestSupport", dependencies: ["ZIPFormat"], path: "Tests/ZIPTestSupport"),
        .testTarget(name: "ZIPFormatTests", dependencies: ["ZIPFormat", "ZIPTestSupport"]),
        // zlib ships with every Apple platform and Linux distribution. Target names must be unique
        // across a whole package graph, so the bridge is named after this package, not `CZlib`.
        .systemLibrary(name: "CZIPDeflateZlib", providers: [.apt(["zlib1g-dev"]), .yum(["zlib-devel"])]),
        .target(name: "ZIPDeflate", dependencies: ["ZIPFormat", "CZIPDeflateZlib"]),
        .testTarget(name: "ZIPDeflateTests", dependencies: ["ZIPDeflate", "ZIPFormat", "ZIPTestSupport"]),
    ],
    swiftLanguageModes: [.v6]
)
