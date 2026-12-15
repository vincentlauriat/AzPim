// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AzPimCore",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "AzPimCore", targets: ["AzPimCore"])
    ],
    targets: [
        // Resources: the core's String Catalog (English source, French).
        .target(name: "AzPimCore", resources: [.process("Resources")]),
        // Fixtures: a store written by the released 1.0 schema (migration test) and the generator that wrote it.
        .testTarget(name: "AzPimCoreTests", dependencies: ["AzPimCore"], resources: [.copy("Fixtures")])
    ]
)
