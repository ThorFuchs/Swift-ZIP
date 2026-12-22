// swift-tools-version: 6.0
import PackageDescription

// Stands in for any package with a zlib bridge named `CZlib`. Keep that name.
let package = Package(
    name: "Neighbour",
    products: [.library(name: "Neighbour", targets: ["Neighbour"])],
    targets: [
        .systemLibrary(name: "CZlib", providers: [.apt(["zlib1g-dev"]), .yum(["zlib-devel"])]),
        .target(name: "Neighbour", dependencies: ["CZlib"]),
    ],
    swiftLanguageModes: [.v6]
)
