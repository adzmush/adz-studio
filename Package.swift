// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AdzStudio",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "AdzStudio",
            path: "Sources/AdzStudio",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
