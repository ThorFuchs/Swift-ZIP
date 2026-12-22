// swift-tools-version: 6.0
import PackageDescription

// Regression for issue #4: ZIPDeflate next to a package that declares a system target named `CZlib`,
// as Swift-Stickers did at 66deac65. SwiftPM refuses a graph that declares a target name twice, even
// if nothing uses it. Neighbour keeps the old name for good, so this doesn't depend on other packages.
//
// ZIP_REVISION builds against a published revision instead of this checkout, to show the old failure.
let zip: Package.Dependency
if let revision = Context.environment["ZIP_REVISION"], !revision.isEmpty {
    zip = .package(url: "https://github.com/ThorFuchs/Swift-ZIP.git", revision: revision)
} else {
    zip = .package(name: "Swift-ZIP", path: "../..")
}

let package = Package(
    name: "ZlibCollision",
    platforms: [.macOS(.v13)],
    dependencies: [zip, .package(path: "Neighbour")],
    targets: [
        .executableTarget(
            name: "ZlibCollision",
            dependencies: [
                .product(name: "ZIPDeflate", package: "Swift-ZIP"),
                .product(name: "Neighbour", package: "Neighbour"),
            ])
    ],
    swiftLanguageModes: [.v6]
)
