// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Folio",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CArchive", linkerSettings: [.linkedLibrary("archive")]),
        .executableTarget(name: "Folio", dependencies: ["CArchive"]),
        .testTarget(name: "FolioTests", dependencies: ["Folio"]),
    ]
)
