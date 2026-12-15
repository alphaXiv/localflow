// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LocalFlow",
    platforms: [.macOS("26.2")],
    products: [.executable(name: "LocalFlow", targets: ["LocalFlowApp"])],
    targets: [
        .target(name: "LocalFlow"),
        .executableTarget(name: "LocalFlowApp", dependencies: ["LocalFlow"]),
        .executableTarget(name: "LocalFlowSettings", dependencies: ["LocalFlow"]),
        .testTarget(name: "LocalFlowTests", dependencies: ["LocalFlow"]),
    ]
)
