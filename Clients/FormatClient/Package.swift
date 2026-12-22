// swift-tools-version: 6.0
import PackageDescription

// A host that links ZIPFormat alone: stored archives, no zlib.
let package = Package(
    name: "FormatClient",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "Swift-ZIP", path: "../..")],
    targets: [
        .executableTarget(name: "FormatClient", dependencies: [.product(name: "ZIPFormat", package: "Swift-ZIP")])
    ],
    swiftLanguageModes: [.v6]
)
