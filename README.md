# DEChartEngine

A native Metal 4 candlestick charting engine for SwiftUI on macOS and iOS.

DEChartEngine draws OHLCV candles on the GPU and wraps them in a SwiftUI view. It has no networking and makes no assumptions about where your data comes from: you hand it an array of `ChartCandle` values.

## Features

- GPU-rendered candlesticks (body and wick) using Metal 4
- SwiftUI `ChartView` backed by `MTKView`
- Pan, zoom, and follow-latest behavior
- Auto-scaled price range with price labels
- Customizable colors and sizes via `ChartStyle`
- Offscreen rendering to `CGImage` for snapshots and tests

## Requirements

| | |
|---|---|
| Xcode | 26 or later |
| Platforms | macOS 26 or later, iOS 26 or later |
| GPU | Metal 4: Apple silicon Macs, and the iPhone and iPad models on [Apple's Metal support list](https://support.apple.com/en-us/102894) |

The iOS Simulator doesn't expose the Metal 4 command APIs, so the engine falls back to the classic Metal command queue there. macOS and physical devices use Metal 4.

If renderer setup fails, the chart stays blank and `CandleRenderer.setupError` describes the problem.

## Installation

DEChartEngine is distributed with Swift Package Manager.

### Package.swift

```swift
dependencies: [
    .package(url: "https://github.com/kstrat2001/de-chart-engine", from: "0.1.0"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "DEChartEngine", package: "de-chart-engine"),
        ]
    ),
]
```

### Xcode

1. Choose **File > Add Package Dependencies…**
2. Enter `https://github.com/kstrat2001/de-chart-engine`.
3. Set the dependency rule to **Up to Next Major Version**, starting at `0.1.0`.
4. Add the **DEChartEngine** library to your app target.

## Usage

```swift
import DEChartEngine
import SwiftUI

struct CandleChart: View {
    let candles: [ChartCandle]
    @State private var viewport = ChartViewport(visibleCount: 150)

    var body: some View {
        ChartView(candles: candles, viewport: $viewport)
            .frame(minWidth: 480, minHeight: 320)
    }
}
```

`ChartView(candles:)` works too. Without a viewport binding, the view manages its own pan and zoom state.

Create candles from whatever data source you use:

```swift
let candle = ChartCandle(
    time: date,
    open: 100,
    high: 103,
    low: 99,
    close: 102,
    volume: 12.5
)
```

`ChartViewport` describes the visible window:

- `visibleCount`: how many candles fit across the view (default 120, clamped between 10 and 3000).
- `rightEdge`: the candle index at the right edge. `nil` follows the newest candle.

### Snapshots

`CandleRenderer` can render offscreen. It is main-actor isolated.

```swift
let renderer = CandleRenderer()
renderer.candles = candles
renderer.viewport = ChartViewport(visibleCount: 150)
let image: CGImage? = renderer.snapshot(width: 1600, height: 800)
```

## Interactions

| Input | Action |
|---|---|
| Drag | Pan |
| Pinch | Zoom |
| Vertical scroll (macOS) | Zoom |
| Horizontal scroll (macOS) | Pan |
| Double-click or double-tap | Return to the newest candle, keeping the zoom level |

Panning back in time stops following live updates. Panning forward to the right edge, or double-clicking, resumes following.

## Architecture

- **View.** `ChartView` hosts an `MTKView` through `NSViewRepresentable` on macOS and `UIViewRepresentable` on iOS, and maps gestures onto `ChartViewport`.
- **Renderer.** `CandleRenderer` copies the visible candles into a per-frame shared buffer and draws them with one instanced draw call, 12 vertices per candle (a wick quad and a body quad). Prices are uploaded relative to the bottom of the visible range to preserve float32 precision.
- **Metal 4.** The renderer uses the Metal 4 command model: `MTL4CommandQueue`, command allocators, argument tables, and residency sets, with three frames in flight. Frames are dropped rather than blocking the main thread when the GPU falls behind.
- **Shaders.** The shaders in `Sources/DEChartEngine/Shaders/` ship as source files and are compiled at runtime with Metal Shading Language 4.0. This keeps the package buildable without Xcode's optional Metal Toolchain download, and is the path planned for user-supplied effect shaders.

## Tests

From the repository root:

```sh
xcodebuild -scheme DEChartEngine -destination 'platform=macOS' test
```

The tests cover viewport math and an offscreen render that checks that candle pixels are drawn.

## Versioning

Releases are git tags that follow [Semantic Versioning](https://semver.org), starting at `0.1.0`. Before 1.0, minor releases may include breaking API changes.

## Contributing

Please open an issue before starting larger changes. Keep the engine free of networking and exchange-specific code, add tests for behavior changes, and keep pull requests focused.

## Roadmap

Planned, not yet implemented:

- Depth chart
- Order book heatmap
- Playback of historical data at variable speed
- Effects system with custom shaders, standardized shader parameters, and saved presets

## License

DEChartEngine is available under the [MIT License](LICENSE).
