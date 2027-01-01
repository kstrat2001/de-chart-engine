# DEChartEngine

**Trading charts that live on the GPU.** A native Metal 4 engine for SwiftUI on macOS and iOS: candlesticks, glowing lines, order book heatmaps, depth charts, and your own shaders.

[![DEChartEngine: candles under an aurora shader, an order book heatmap, a glowing line, a CRT effect, a zoom out to 3,000 candles, and a depth chart](Media/reel.webp)](https://github.com/kstrat2001/de-chart-engine/releases/latest/download/reel.mp4)

<sub>Every frame above is drawn by the engine, on synthetic market data. Click for the 1080p, 60 fps video.</sub>

- **100,000 candles cost the same as 1,000.** 0.07 ms of CPU time per frame either way, and 0.16 ms on the GPU ([how it was measured](#performance)).
- **Never waits for your UI.** Frames are drawn on their own thread at the display's refresh rate, up to 120 Hz. SwiftUI can be busy; the chart keeps moving.
- **Down to the metal.** Metal 4 command queues, argument tables and residency sets, tile memory instead of extra passes, and a price tick that writes one 16-byte candle.
- **Effects you can write yourself.** Give it one Metal function. It gets sliders, presets and blending like the built-in ones.
- **No dependencies, no networking.** You hand it `ChartCandle` values; where they come from is your business.

```swift
import DEChartEngine
import SwiftUI

struct PriceChart: View {
    let candles: [ChartCandle]

    var body: some View {
        ChartView(candles: candles, series: .candlesAndLine, effects: ChartPreset.neon.effects)
    }
}
```

That is a complete chart, with pan, zoom, crosshair, volume, axis labels and a live price.

**Contents:** [Install](#installation) · [Features](#features) · [Usage](#usage) · [Order book heatmap](#order-book-heatmap) · [Depth chart](#depth-chart) · [Playback](#playback) · [Custom shaders](#write-your-own-effects) · [How it works](#architecture) · [Performance](#performance) · [Demo app](#demo-app)

## Features

| | |
|---|---|
| **Series** | Candlesticks, antialiased lines with an area fill, or both. Volume bars below. |
| **Live prices** | The newest candle eases to each price instead of popping, and the price axis glides with it. |
| **[Order book heatmap](#order-book-heatmap)** | Resting orders over time and price, behind the candles. |
| **[Depth chart](#depth-chart)** | Cumulative bids and asks that ease from book to book. |
| **[Playback](#playback)** | Play, pause, step and scrub through history at any speed, while candles form inside. |
| **[Effects](#effects)** | Glow, grid, pulse and more, each described by a manifest you can build controls from. |
| **[Custom shaders](#write-your-own-effects)** | Your own Metal functions, compiled in the background, with errors at your line numbers. |
| **Interaction** | Pan, zoom, follow the newest candle, and a crosshair with an OHLCV readout. |
| **[Price lines](#price-lines)** | Entries, stops, targets and limit orders that stay glued to the moving axis. |
| **[Snapshots](#snapshots)** | The same chart as a `CGImage`, without a window. |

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
    .package(url: "https://github.com/kstrat2001/de-chart-engine", from: "0.2.1"),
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
struct TradingChart: View {
    let candles: [ChartCandle]
    @State private var viewport = ChartViewport(visibleCount: 150)

    var body: some View {
        ChartView(candles: candles, viewport: $viewport, series: .candlesAndLine, effects: ChartPreset.synthwave.effects, title: "BTC · 1m")
            .frame(minWidth: 480, minHeight: 320)
    }
}
```

- `series`: `.candles` (default), `.line`, or `.candlesAndLine`.
- `lineValues`: values to plot as the line, one per candle. Defaults to the closes.
- `effects`: a `ChartEffects` value. Defaults to the built-in defaults.
- `style`: a `ChartStyle` with the colors, the volume bars, and which labels to show.
- Without a viewport binding, the chart manages its own pan and zoom.

`ChartViewport` describes the visible window: `visibleCount` (default 120, clamped between 10 and 3000), `rightEdge` (`nil` follows the newest candle), and `manualPriceRange` (`nil` fits the prices in view).

For a busy live feed, keep the candles in a `ChartCandleBuffer` and pass it with its `version`. A new price then changes one candle, and nothing copies the rest:

```swift
struct LiveChart: View {
    let buffer: ChartCandleBuffer
    let version: UInt64 // what buffer.merge(candle) returned last

    var body: some View {
        ChartView(candleBuffer: buffer, version: version)
    }
}
```

### Price lines

```swift
struct PositionChart: View {
    let candles: [ChartCandle]

    var body: some View {
        ChartView(candles: candles, priceLines: [
            ChartPriceLine(id: "entry", price: 46_200, color: [0.15, 0.80, 0.55, 1], tag: "LONG 0.50"),
            ChartPriceLine(id: "stop", price: 45_400, color: [0.93, 0.27, 0.33, 1], dashPattern: [5, 4], tag: "SL"),
        ])
    }
}
```

### Order book heatmap

![Order book heatmap: bids in blue below the price, asks in violet above it, large walls in gold](Media/heatmap.webp)

See where liquidity rests, not only where the price traded. Every order book snapshot becomes a column behind the candles, on the same time and price axes: bids in blue, asks in violet, unusually large walls in gold. Zoom out and walls stay visible, because each coarser level keeps the largest size it covers.

```swift
struct HeatmapChart: View {
    let candles: [ChartCandle]
    let book: OrderBookHistory // OrderBookHistory(bucketSize: 10)

    var body: some View {
        ChartView(candles: candles, effects: effects)
            .orderBook(book)
    }

    private var effects: ChartEffects {
        var effects = ChartEffects.standard
        effects.setEnabled(true, "heatmap")
        return effects
    }
}
```

From any thread, whenever your feed delivers a book:

```swift
func received(_ bids: [OrderBookLevel], _ asks: [OrderBookLevel], in book: OrderBookHistory) {
    book.append(OrderBookSnapshot(time: .now, bids: bids, asks: asks))
}
```

A full day at one snapshot a second, 20 levels a side, takes 29 MB. The oldest snapshots make room once the history reaches its `memoryBudget` (64 MiB by default).

### Depth chart

![Depth chart: cumulative bids in green and asks in red, with the sizes at the pointer](Media/depth.webp)

Cumulative bids and asks of an order book. Hand it a new snapshot whenever one arrives; the curves ease to it. Hover or drag to compare both sides at the same distance from the mid price, pinch or scroll to zoom, double-tap to reset.

```swift
struct MarketDepth: View {
    let book: OrderBookSnapshot // replaced whenever a new one arrives

    var body: some View {
        DepthChartView(book: book)
            .frame(minHeight: 240)
    }
}
```

Levels may be unsorted, and thousands a side are fine. For a look of your own, pass a `DepthChartStyle` and any `ChartEffects`, such as `ChartPreset.neon.effects`. `DepthChartRenderer` draws the same chart to a `CGImage`.

### Playback

Give the chart a history and watch it form again: play, pause, change speed while it plays, step by one candle, or scrub anywhere. Candles form inside, along your trades or finer candles if you have them, otherwise along a repeatable path that ends exactly on the real candle.

```swift
struct Replay: View {
    @State private var playback: ChartPlayback
    @State private var viewport = ChartViewport(visibleCount: 150)

    init(candles: [ChartCandle]) {
        _playback = State(initialValue: ChartPlayback(candles: candles, speed: 600, leadIn: 100))
    }

    var body: some View {
        VStack(spacing: 0) {
            ChartView(playback: playback, viewport: $viewport)
            ChartPlaybackControls(playback: playback)
        }
        .onAppear { playback.play() }
    }
}
```

While the controls have focus, Space plays and pauses, the arrow keys step, and Shift with an arrow key changes the speed; `chartPlaybackKeys(_:)` adds the same keys to a view of your own. `speed` is market time per real time; `candlesPerSecond` is the same as a pace. `load` keeps the pace: 4 candles per second unless you set either one. Time without candles, such as a weekend, is skipped. With `ChartView(playback:viewport:).orderBook(history)`, the heatmap, its colors and the crosshair stop at the playhead, so later books stay hidden until the playback reaches them. Filter other data by `playback.currentTime` to let it follow.

### Effects

Each effect has an `EffectManifest` listing its parameters. `EffectLibrary.builtIn` holds the built-in ones:

| Effect | Parameters |
|---|---|
| `line` | `width`, `color`, `fill`, `fillOpacity`, `fillFade` |
| `glow` | `intensity`, `radius`, `falloff`, `color`, `coreHeat`, `pulseSpeed`, `pulseAmount` |
| `volume` | `height`, `opacity` |
| `crosshair` | `readout`, `opacity` |
| `heatmap` | `opacity`, `intensity`, `contrast`, `bidColor`, `askColor`, `wallColor` |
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

### Write your own effects

![Four custom effects: aurora, bloom, price lens and CRT](Media/shaders.webp)

Give the chart a Metal function and a list of parameters. The engine compiles it in the background and runs it on the GPU with the rest of the frame. Its values work with presets and blending like the built-in ones, and a mistake is reported with the line number in your source.

```swift
let vignette = ChartShader(
    manifest: EffectManifest(id: "vignette", name: "Vignette", summary: "Darker corners.", strengthKey: "amount", parameters: [
        .float("amount", "Amount", default: 0.6, range: 0...1, help: "How dark the corners get."),
        .color("tint", "Tint", default: [0, 0, 0, 1], help: "What they fade to."),
    ]),
    source: """
    float4 effect(float4 color, ChartInput in, Params p) {
        float edge = smoothstep(0.5, 1.0, length(in.uv - 0.5) * 1.414);
        color.rgb = mix(color.rgb, p.tint.rgb, edge * p.amount);
        return color;
    }
    """)

struct VignetteChart: View {
    let candles: [ChartCandle]
    @State private var effects = ChartPreset.neon.effects.adding([vignette.manifest])

    var body: some View {
        ChartView(candles: candles, series: .line, effects: effects)
            .chartShaders([vignette]) { status in
                for error in status.compactMap(\.error) { print(error) }
            }
    }
}
```

Shaders also get the time, the newest price's position and its direction, so an effect can move with the market. Create one with `reads: .frame` to sample or blur the finished chart. The demo has four to start from in `Demo/Shaders`: aurora, bloom, price lens and CRT. Shaders run on the GPU, so only register code you trust. Presets store an effect's settings, never its code.

### Live candle

Update the last candle in place (same open time) and the chart eases to it instead of popping: the drawn open, high, low and close of the newest candle move a fraction of the way to their targets each frame, `1 − exp(−3·dt / smoothing)`, so `smoothing` (seconds) is the time to cover about 95% of a jump, whatever the display's refresh rate. A new candle grows from its open. `axisSmoothing` eases the auto-fit price range itself: when a new high or low appears, the visible range, the grid and the axis labels glide to it instead of jumping, using the same frame-rate independent curve. Panning, zooming, switching series or loading different data snap straight to the new range, so navigation never lags. Set it to 0 for an instant axis.

`pulse` brightens the live candle with a slow sine (`pulseSpeed` in Hz). `priceLine` draws a dashed line at the drawn last price, and `label` shows it as a tag on the right edge, green when the candle (or line) is up and red when down. The label is a SwiftUI overlay that follows the easing line every frame. Set `smoothing` to 0 for instant updates, or disable the effect to turn all of this off.

### Grid

The grid is the `grid` effect, on by default and drawn beneath the series. Horizontal lines sit at round prices and vertical lines at time boundaries that suit the zoom (15 minutes, hourly, daily and so on). Hour, day, or month boundaries are emphasized by `majorBoost`. Both adapt as you pan and zoom. Lines are whole-pixel rectangles, so they stay crisp at any scale.

`ChartView` labels the right edge (prices) and the bottom edge (times) from the same ticks. Turn the labels off with `ChartStyle.showsPriceLabels` and `showsTimeLabels`, and the grid with `effects.setEnabled(false, "grid")`. They lie over the chart; with `style.axisPlacement = .outside` they stand beside it and never cover a candle. The live price, the crosshair and price lines use the decimals of the newest candle, or the ones you set in `style.priceFractionDigits`. If your app shows something at the top left of the chart, set `style.tagTopInset` to its height, and the tags of price lines stay below it. To place your own labels, use `GridAxes.make(candles:lineValues:series:viewport:size:)`, or the pure functions `GridTicks.priceAxis` and `GridTicks.timeAxis`.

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
| Hover, or touch and hold | Crosshair with the candle's values |
| Double-click or double-tap | Return to the newest candle, keeping the zoom level |

## Architecture

- **View.** `ChartView` hosts a `CAMetalLayer` view and maps gestures onto `ChartViewport`. Frames render on a dedicated thread driven by `CAMetalDisplayLink` at the display's refresh rate (120 Hz on ProMotion), so SwiftUI work on the main thread never delays a frame and frames never block the main thread. `ChartRenderer` also works as an `MTKViewDelegate` (main-thread rendering) and offscreen.
- **Data on the GPU, camera in the shader.** Candles (open, high, low, close) and line values live in GPU buffers in data space, relative to a base price for float32 precision. New data is written from the first sample that changed (an append or the live candle), never rebuilt per frame. The easing candle is the only thing written every frame: its drawn values are a tail write of one 16-byte candle (plus one line sample) into the current frame's buffer, and the last-price line is one extra grid instance. The animation clock is the render thread's, so it costs the main thread nothing. Pan, zoom and the price auto-fit are a camera uniform that the vertex shaders apply; line capsules and glow are expanded in screen space after the transform. The visible min/max comes from a segment tree in O(log n).
- **Grid.** One instanced quad per line, drawn first. `GridTicks` computes tick positions on the CPU and they are snapped to whole pixels. Lines are rebuilt only when the viewport, size, data or grid settings change.
- **Lines and glow.** Each line segment is a quad around a capsule whose distance field is evaluated in the fragment shader, so joins, caps, antialiasing, and glow come from the same distance. Segments render into a memoryless layer with max blending and are composited in tile memory, so overlapping segments don't double up.
- **Metal 4.** `MTL4CommandQueue`, command allocators, argument tables, and residency sets, with three frames in flight. The render thread waits for a free frame slot instead of dropping frames.
- **Heatmap.** Each order book snapshot is written to GPU memory as it arrives, in segments of up to 1,024 snapshots, with coarser levels for zoomed-out views built as it arrives. The shader looks sizes up per pixel, so the cost depends on the pixels, not on the length of the history.
- **Custom effects.** Effects that only change a pixel's color run in the chart's own render pass, in tile memory. Only effects that sample the finished chart add a pass, and only while they are on.
- **Shaders.** The shaders in `Sources/DEChartEngine/Shaders/` ship as source and are compiled at runtime with Metal Shading Language 4.0, so the package builds without Xcode's optional Metal Toolchain download. Finished pipelines are cached on disk for the next launch. With the toolchain, `Scripts/compile-metallib.sh` precompiles the shaders, and the engine then prefers those.

## Performance

| Chart | CPU per frame | GPU per frame |
|---|---|---|
| 120 of 1,000 candles in view | 0.07 ms | 0.16 ms |
| 120 of 100,000 candles in view | 0.07 ms | 0.16 ms |
| 3,000 of 100,000 candles in view | 0.08 ms | 0.19 ms |
| Glowing line, 120 of 100,000 in view | 0.08 ms | 0.78 ms |
| Glowing line, 3,000 of 100,000 in view | 0.10 ms | 4 ms |

MacBook Pro with M5 Max, release build, 2880 × 1800 pixels, drawn offscreen. Every frame has a new price and a different position, so nothing is reused. Medians of 600 frames each. Four runs agreed within 0.01 ms, except on the last GPU time (3.7 to 4.6 ms). A new price takes under 0.001 ms. At 120 Hz a frame has 8.3 ms. Run it on your Mac:

```sh
DECHART_SPEED=1 swift test -c release -Xswiftc -enable-testing --filter SpeedTests
```

### Measure your own app

`ChartPerfMonitor.shared` is built-in frame instrumentation, off by default. When enabled (`isEnabled`, or the demo's `--perf` / ⌘⇧P) it reports every half second: fps against the display's target, frame interval (avg, p99, worst, from drawable presentation times), CPU per frame split into prepare (data sync, uniforms, grid) and encode, SwiftUI update time, drawable wait, start-to-present latency, and GPU time per command buffer (Metal 4 commit feedback). `ChartPerfHUD()` shows it as an overlay, and `logsToConsole` prints a line every two seconds.

The renderer always emits signpost intervals (Frame, Prepare, Encode, DrawableWait, Update) under Points of Interest in subsystem `com.darklyenergized.dechart`, so Instruments' Metal System Trace lines up with these phases.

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

**Playback** plays the loaded history back, and ⌘D shows the order book's depth chart under the candles. The replay's order book is synthetic. Live, the heatmap starts when the chart opens, because the exchange has no book history.

The showcase (**Demo > Run Showcase**, ⌘R) slides the panel open and drives the same controls, so the sliders move as the look changes. For videos, record the real window rather than rendering offscreen: `--render-showcase` can't draw SwiftUI controls or axis labels.

Launch arguments, useful for recording:

| Argument | Effect |
|---|---|
| `--replay` | Start on replay data |
| `--series candles\|line\|both` | Initial series |
| `--preset <name>` | Apply a preset from the panel's menu |
| `--heatmap` | Start with the order book heatmap on |
| `--depth` | Show the depth chart |
| `--playback-speed <x>` | Play the loaded history back at `x` times market speed |
| `--effects` | Open the effects panel |
| `--panel-section <id>` | Open the panel scrolled to `top` or an effect id, such as `glow` |
| `--no-panel` | Keep the panel closed during the showcase |
| `--window <W>x<H>` | Set the window size (macOS) |
| `--perf` | Show the performance HUD and log frame timing every two seconds (HUD also **Demo > Performance HUD**, ⌘⇧P) |
| `--front` | Float the window above others without taking focus, so timing isn't measured on an occluded window (macOS) |
| `--showcase` | Run the scripted feature tour on replay data (also **Demo > Run Showcase**, ⌘R) |
| `--clean` | Hide controls and labels (⌘⇧H) |
| `--captions` | Show captions during the showcase |
| `--render-showcase <dir>` | Render the chart offscreen to PNG frames (no panel or labels), then quit |
| `--render-reel <dir>` | Render this README's video offscreen to PNG frames, then quit. `Scripts/make-reel.sh` also encodes it |

## Tests

```sh
swift test
(cd Demo/DEMarketData && swift test)
(cd Demo && xcodegen generate && xcodebuild -scheme DEChart -destination 'platform=macOS' test)
```

The engine tests render offscreen and check pixels as well as math: what is drawn where, live easing, incremental uploads, order book history under load, playback at every speed, and shaders that don't compile.

## Versioning

Releases are git tags that follow [Semantic Versioning](https://semver.org). Before 1.0, minor releases may include breaking API changes. `CandleRenderer` is now a deprecated alias for `ChartRenderer`.

## Contributing

Ideas, bug reports and shaders are welcome. Please open an issue before starting larger changes. Keep the engine free of networking and exchange-specific code, add tests for behavior changes, and keep pull requests focused.

## License

DEChartEngine is available under the [MIT License](LICENSE).
