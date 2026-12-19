// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SURG3",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "SURG3",
            path: "Sources/SURG3"
        )
    ]
)
