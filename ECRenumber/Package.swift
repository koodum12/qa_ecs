// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ECRenumber",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "ECRenumber", path: "Sources/ECRenumber")
    ]
)
