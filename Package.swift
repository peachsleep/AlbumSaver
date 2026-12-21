// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "AlbumSaver",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "MediaRemoteBridge", path: "Sources/MediaRemoteBridge",
                publicHeadersPath: "include"),
        .executableTarget(name: "AlbumSaver", dependencies: ["MediaRemoteBridge"], path: "Sources/AlbumSaver",
                          swiftSettings: [.swiftLanguageMode(.v5)],
                          linkerSettings: [.linkedLibrary("sqlite3")])
    ]
)
