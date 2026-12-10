// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "JotCore", platforms: [.macOS(.v14)], products: [
    .library(name: "JotCore", targets: ["JotCore"]),
    .library(name: "JotLabCore", targets: ["JotLabCore"]),
    .executable(name: "jot", targets: ["JotCLI"])
], dependencies: [
    .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "5c19d5e12320e22bbfb7a1877b089d2665a69add"),
    // SQLCipher built from source: the transcript database is encrypted page by page. The product replaces the system SQLite, so no target links libsqlite3.
    .package(url: "https://github.com/skiptools/swift-sqlcipher.git", revision: "cf5c89ad63146db3a4258a1e26da4d2b3fa4a087")
], targets: [
    .target(name: "JotCore", dependencies: [.product(name: "SQLCipher", package: "swift-sqlcipher")]),
    .target(name: "JotLabCore", dependencies: ["JotCore"]),
    .target(name: "JotEngine", dependencies: ["JotCore", .product(name: "FluidAudio", package: "FluidAudio")]),
    .executableTarget(name: "JotCLI", dependencies: ["JotCore"]),
    .testTarget(name: "JotCoreTests", dependencies: ["JotCore", .product(name: "SQLCipher", package: "swift-sqlcipher")]),
    .testTarget(name: "JotLabCoreTests", dependencies: ["JotLabCore", "JotCore"]),
    .testTarget(name: "JotEngineTests", dependencies: ["JotEngine", .product(name: "FluidAudio", package: "FluidAudio")]),
    .testTarget(name: "JotCLITests", dependencies: ["JotCLI"])
], swiftLanguageModes: [.v6])
