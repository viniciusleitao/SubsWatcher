// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SubsWatcher",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SubsWatcher",
            path: "Sources/SubsWatcher"
        ),
    ]
)
