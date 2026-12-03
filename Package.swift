// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RySSHDesktop",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.10.1")
    ],
    targets: [
        .executableTarget(name: "RySSH", dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")], path: "desktop")
    ]
)
