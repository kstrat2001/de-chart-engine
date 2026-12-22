// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DEMarketData",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "DEMarketData", targets: ["DEMarketData"]),
    ],
    targets: [
        .target(name: "DEMarketData"),
        .testTarget(name: "DEMarketDataTests", dependencies: ["DEMarketData"]),
    ]
)
