// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PRMonitor",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PRMonitor", targets: ["PRMonitor"])],
    targets: [
        .target(name: "PRMonitorCore"),
        .executableTarget(name: "PRMonitor", dependencies: ["PRMonitorCore"], resources: [.process("Resources")]),
        .testTarget(name: "PRMonitorCoreTests", dependencies: ["PRMonitorCore"]),
        .testTarget(name: "PRMonitorAppTests", dependencies: ["PRMonitor"])
    ],
    swiftLanguageModes: [.v5]
)
