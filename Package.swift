// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "DSHCLI",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(
            name: "DSHCLI",
            path: "Sources/DSHCLI"
        )
    ]
)
