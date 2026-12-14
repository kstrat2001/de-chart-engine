// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DEChartEngine",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "DEChartEngine", targets: ["DEChartEngine"]),
    ],
    targets: [
        .target(
            name: "DEChartEngine",
            // Shader source ships as a resource and is compiled at runtime (see ShaderLibrary.swift).
            resources: [.copy("Shaders")]
        ),
        .testTarget(name: "DEChartEngineTests", dependencies: ["DEChartEngine"]),
    ]
)
