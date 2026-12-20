// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "AlbumSaver",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "AlbumSaver", path: "Sources/AlbumSaver",
                          swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
