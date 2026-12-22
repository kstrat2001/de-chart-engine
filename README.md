# DEChartEngine

A native Metal 4 charting engine for SwiftUI on macOS and iOS: candlesticks, antialiased lines, and GPU effects such as glow.

DEChartEngine has no networking and makes no assumptions about where your data comes from: you hand it an array of `ChartCandle` values.

## Features

- GPU-rendered candlesticks (body and wick) using Metal 4
- Line series with round joins and caps, antialiased at any width, with an optional gradient area fill
- Candles, line, or a line over candles, sharing one viewport
- Glow effect with falloff, core heat, and an animated pulse
- Live candle: the forming candle grows and shrinks smoothly toward each new price (frame-rate independent), with a last-price line and a right-edge price label colored up or down
- Price and time grid at round steps (1, 2 or 5 × 10ⁿ), pixel-aligned, with axis labels from the same ticks
- Effect parameters described by manifests (name, type, default, range), so UIs can be generated from them
- Presets saved and loaded as versioned JSON
- SwiftUI `ChartView` with pan, zoom, follow-latest, and price labels
- Offscreen rendering to `CGImage` for snapshots and tests

## Requirements

| | |
|---|---|
| Xcode | 26 or later |
| Platforms | macOS 26 or later, iOS 26 or later |
| GPU | Metal 4: Apple silicon Macs, and the iPhone and iPad models on [Apple's Metal support list](https://support.apple.com/en-us/102894) |

The iOS Simulator doesn't expose the Metal 4 command APIs, so the engine falls back to the classic Metal command queue there. macOS and physical devices use Metal 4.

If renderer setup fails, the chart stays blank and `ChartRenderer.setupError` describes the problem.

## Installation

DEChartEngine is distributed with Swift Package Manager.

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

In Xcode, choose **File > Add Package Dependencies…**, enter `https://github.com/kstrat2001/de-chart-engine`, and add the **DEChartEngine** library to your app target.

## Usage

```swift
import DEChartEngine
import SwiftUI

struct PriceChart: View {
    let candles: [ChartCandle]
    @State private var viewport = ChartViewport(visibleCount: 150)

    var body: some View {
        ChartView(candles: candles, viewport: $viewport, series: .candlesAndLine, effects: ChartPreset.neon.effects)
            .frame(minWidth: 480, minHeight: 320)
    }
}
```

- `series`: `.candles` (default), `.line`, or `.candlesAndLine`.
- `lineValues`: values to plot as the line, one per candle. Defaults to the closes.
- `effects`: a `ChartEffects` value. Defaults to the built-in defaults.
- Without a viewport binding, `ChartView(candles:)` manages its own pan and zoom.

`ChartViewport` describes the visible window: `visibleCount` (default 120, clamped between 10 and 3000) and `rightEdge` (`nil` follows the newest candle).

### Effects

Each effect has an `EffectManifest` listing its parameters. `EffectLibrary.builtIn` holds the built-in ones:

| Effect | Parameters |
|---|---|
| `line` | `width`, `color`, `fill`, `fillOpacity`, `fillFade` |
| `glow` | `intensity`, `radius`, `falloff`, `color`, `coreHeat`, `pulseSpeed`, `pulseAmount` |
| `grid` | `color`, `opacity`, `width`, `majorBoost`, `dashed`, `dashLength`, `horizontal`, `vertical` |
| `live` | `smoothing`, `pulse`, `pulseSpeed`, `priceLine`, `lineOpacity`, `label`, `axisSmoothing` |

Each parameter is a float with a range, a toggle, or a color, with a default and a help string. Values are clamped to the manifest, and missing values fall back to defaults.

```swift
var effects = ChartEffects.standard
effects.set(.float(24), "glow", "radius")
effects.set(.color([1, 0.5, 0.2, 1]), "glow", "color")
effects.setEnabled(false, "glow")

// Blend between two looks, for example to animate a transition.
let halfway = ChartEffects.interpolate(ChartPreset.minimal.effects, ChartPreset.neon.effects, 0.5)
```

### Live candle

Update the last candle in place (same open time) and the chart eases to it instead of popping: the drawn open, high, low and close of the newest candle move a fraction of the way to their targets each frame, `1 − exp(−3·dt / smoothing)`, so `smoothing` (seconds) is the time to cover about 95% of a jump, whatever the display's refresh rate. A new candle grows from its open. `axisSmoothing` eases the auto-fit price range itself: when a new high or low appears, the visible range, the grid and the axis labels glide to it instead of jumping, using the same frame-rate independent curve. Panning, zooming, switching series or loading different data snap straight to the new range, so navigation never lags. Set it to 0 for an instant axis.

`pulse` brightens the live candle with a slow sine (`pulseSpeed` in Hz). `priceLine` draws a dashed line at the drawn last price, and `label` shows it as a tag on the right edge, green when the candle (or line) is up and red when down. The label is a SwiftUI overlay that follows the easing line every frame. Set `smoothing` to 0 for instant updates, or disable the effect to turn all of this off.

### Grid

The grid is the `grid` effect, on by default and drawn beneath the series. Horizontal lines sit at round prices and vertical lines at time boundaries that suit the zoom (15 minutes, hourly, daily and so on). Hour, day, or month boundaries are emphasized by `majorBoost`. Both adapt as you pan and zoom. Lines are whole-pixel rectangles, so they stay crisp at any scale.

`ChartView` labels the right edge (prices) and the bottom edge (times) from the same ticks. Turn the labels off with `ChartStyle.showsPriceLabels` and `showsTimeLabels`, and the grid with `effects.setEnabled(false, "grid")`. To place your own labels, use `GridAxes.make(candles:lineValues:series:viewport:size:)`, or the pure functions `GridTicks.priceAxis` and `GridTicks.timeAxis`.

### Presets

A `ChartPreset` is a named set of effect values and, optionally, a series. Built-in presets: `classic`, `neon`, `ember`, `synthwave`, `minimal`.

```swift
let data = try ChartPreset(name: "Mine", series: .line, effects: effects).jsonData()
let preset = try ChartPreset(jsonData: data)
```

```json
{
  "format": "dechart.preset",
  "version": 1,
  "name": "Mine",
  "series": ["line"],
  "effects": [
    { "id": "line", "enabled": true, "values": { "width": 2, "color": [0.35, 0.85, 1, 1], "fill": true } },
    { "id": "glow", "enabled": true, "values": { "radius": 24, "intensity": 0.9 } }
  ]
}
```

Colors are `[r, g, b, a]` from 0 to 1. Loading rejects files with another `format` or a newer `version`.

### Snapshots

`ChartRenderer` can render offscreen. It is main-actor isolated.

```swift
let renderer = ChartRenderer()
renderer.candles = candles
renderer.series = .line
renderer.effects = ChartPreset.neon.effects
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

## Architecture

- **View.** `ChartView` hosts a `CAMetalLayer` view and maps gestures onto `ChartViewport`. Frames render on a dedicated thread driven by `CAMetalDisplayLink` at the display's refresh rate (120 Hz on ProMotion), so SwiftUI work on the main thread never delays a frame and frames never block the main thread. `ChartRenderer` also works as an `MTKViewDelegate` (main-thread rendering) and offscreen.
- **Data on the GPU, camera in the shader.** Candles (open, high, low, close) and line values live in GPU buffers in data space, relative to a base price for float32 precision. New data is written from the first sample that changed (an append or the live candle), never rebuilt per frame. The easing candle is the only thing written every frame: its drawn values are a tail write of one 16-byte candle (plus one line sample) into the current frame's buffer, and the last-price line is one extra grid instance. The animation clock is the render thread's, so it costs the main thread nothing. Pan, zoom and the price auto-fit are a camera uniform that the vertex shaders apply; line capsules and glow are expanded in screen space after the transform. The visible min/max comes from a segment tree in O(log n).
- **Grid.** One instanced quad per line, drawn first. `GridTicks` computes tick positions on the CPU and they are snapped to whole pixels. Lines are rebuilt only when the viewport, size, data or grid settings change.
- **Lines and glow.** Each line segment is a quad around a capsule whose distance field is evaluated in the fragment shader, so joins, caps, antialiasing, and glow come from the same distance. Segments render into a memoryless layer with max blending and are composited in tile memory, so overlapping segments don't double up.
- **Metal 4.** `MTL4CommandQueue`, command allocators, argument tables, and residency sets, with three frames in flight. The render thread waits for a free frame slot instead of dropping frames.
- **Shaders.** The shaders in `Sources/DEChartEngine/Shaders/` ship as source and are compiled at runtime with Metal Shading Language 4.0, so the package builds without Xcode's optional Metal Toolchain download.

## Demo app

`Demo/` contains a macOS and iOS demo app that uses every feature. It isn't part of the package. It adds a `DEMarketData` package with a read-only Hyperliquid source and a deterministic replay source.

Live candles: `HyperliquidSource` keeps the forming candle current from the trades stream (close is the last trade, high and low extend, volume accumulates), publishes it at most once per frame, starts the next candle at the interval boundary on its own clock, and lets the exchange's candle message replace it whenever it arrives (`LiveCandleBuilder`, `LiveCandleMerger`). The replay source can emit ticks inside each candle (`ticksPerCandle`): a seeded random walk that reaches the candle's exact high and low and ends at its close, so offline demos and the showcase show candles forming. The demo's synthetic replay uses 40 ticks per candle.

```sh
brew install xcodegen
cd Demo
xcodegen generate
open DEChart.xcodeproj
```

Run the **DEChart** scheme. The toolbar switches data source, market, interval, and series. The sidebar button (or ⌘E) slides open the effects panel on the left. Its controls are generated from the manifests: sliders, switches and color pickers for line, glow and grid, with preset and series pickers on top and JSON preset save and load. The panel scrolls, and help text is in tooltips.

The showcase (**Demo > Run Showcase**, ⌘R) slides the panel open and drives the same controls, so the sliders move as the look changes. For videos, record the real window rather than rendering offscreen: `--render-showcase` can't draw SwiftUI controls or axis labels.

Launch arguments, useful for recording:

| Argument | Effect |
|---|---|
| `--replay` | Start on replay data |
| `--series candles\|line\|both` | Initial series |
| `--preset <name>` | Apply a built-in preset |
| `--effects` | Open the effects panel |
| `--panel-section top\|line\|live\|glow\|grid` | Open the panel scrolled to a section |
| `--no-panel` | Keep the panel closed during the showcase |
| `--window <W>x<H>` | Set the window size (macOS) |
| `--perf` | Show the performance HUD and log frame timing every two seconds (HUD also **Demo > Performance HUD**, ⌘⇧P) |
| `--front` | Float the window above others without taking focus, so timing isn't measured on an occluded window (macOS) |
| `--showcase` | Run the scripted feature tour on replay data (also **Demo > Run Showcase**, ⌘R) |
| `--clean` | Hide controls and labels (⌘⇧H) |
| `--captions` | Show captions during the showcase |
| `--render-showcase <dir>` | Render the chart offscreen to PNG frames (no panel or labels), then quit |

## Performance

`ChartPerfMonitor.shared` is built-in frame instrumentation, off by default. When enabled (`isEnabled`, or the demo's `--perf` / ⌘⇧P) it reports every half second: fps against the display's target, frame interval (avg, p99, worst, from drawable presentation times), CPU per frame split into prepare (data sync, uniforms, grid) and encode, SwiftUI update time, drawable wait, start-to-present latency, and GPU time per command buffer (Metal 4 commit feedback). `ChartPerfHUD()` shows it as an overlay, and `logsToConsole` prints a line every two seconds.

The renderer always emits signpost intervals (Frame, Prepare, Encode, DrawableWait, Update) under Points of Interest in subsystem `com.darklyenergized.dechart`, so Instruments' Metal System Trace lines up with these phases.

## Tests

```sh
xcodebuild -scheme DEChartEngine -destination 'platform=macOS' test
(cd Demo/DEMarketData && swift test)
(cd Demo && xcodegen generate && xcodebuild -scheme DEChart -destination 'platform=macOS' test)
```

The engine tests cover viewport math, the min/max index and incremental GPU uploads, line geometry, the parameter model, preset round-trips, and offscreen renders of candles, lines, glow, the grid and the last-price line, and the price camera's easing (settling, frame-rate independence, snapping on navigation), and the live candle's easing math (frame-rate independence, settling, wick covering the body) and animator (growth from the open, rollover, retirement). The DEMarketData tests cover the trade merge (close, range, volume, authoritative candle, rollover by trade and by clock, stale and repeated trades, coalescing) and the replay's intra-candle walk. The demo tests cover the showcase timeline and launch options.

## Versioning

Releases are git tags that follow [Semantic Versioning](https://semver.org). Before 1.0, minor releases may include breaking API changes. `CandleRenderer` is now a deprecated alias for `ChartRenderer`.

## Contributing

Please open an issue before starting larger changes. Keep the engine free of networking and exchange-specific code, add tests for behavior changes, and keep pull requests focused.

## Roadmap

Planned, not yet implemented:

- Custom effect shaders loaded at runtime, using the same manifest and preset format
- Depth chart
- Order book heatmap
- Playback of historical data at variable speed

## License

DEChartEngine is available under the [MIT License](LICENSE).
