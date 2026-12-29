// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "herdofmacs",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "herd", targets: ["herd"])],
    dependencies: [.package(url: "https://github.com/jpsim/Yams.git", exact: "5.1.3")],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "CProcess"),
        .target(name: "HerdOfMacsCore", dependencies: ["Yams", "CSQLite", "CProcess"],
                linkerSettings: [.linkedFramework("IOKit", .when(platforms: [.macOS]))]),
        .executableTarget(name: "herd", dependencies: ["HerdOfMacsCore"]),
        .executableTarget(name: "HerdOfMacs", dependencies: ["HerdOfMacsCore"]),
        .testTarget(name: "HerdOfMacsCoreTests", dependencies: ["HerdOfMacsCore", "CProcess"])
    ]
)
