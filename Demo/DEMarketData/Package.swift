// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DEMarketData",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "DEMarketData", targets: ["DEMarketData"]),
    ],
    dependencies: [
        // Named, because a checkout's folder can have any name.
        .package(name: "DEChartEngine", path: "../.."),
    ],
    targets: [
        .target(name: "DEMarketData", dependencies: [.product(name: "DEChartEngine", package: "DEChartEngine")]),
        .testTarget(name: "DEMarketDataTests", dependencies: ["DEMarketData"]),
    ]
)
