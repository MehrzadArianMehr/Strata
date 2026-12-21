// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Strata",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Strata", targets: ["Strata"]),
        .executable(name: "strata-check", targets: ["StrataCheck"]),
    ],
    targets: [
        .target(name: "StrataCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "Strata", dependencies: ["StrataCore"]),
        .executableTarget(name: "StrataCheck", dependencies: ["StrataCore"]),
    ]
)
