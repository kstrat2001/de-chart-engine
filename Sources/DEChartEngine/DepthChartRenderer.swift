import CoreGraphics
import Foundation
import Metal
import QuartzCore
import os
import simd

/// Colors and labels of a depth chart. Colors are sRGB RGBA (straight alpha).
/// Line width, fill, glow, grid and easing come from the same `ChartEffects` a `ChartView` uses, so presets apply to both.
public struct DepthChartStyle: Sendable, Equatable {
    public var background: SIMD4<Double> = [0.05, 0.06, 0.08, 1]
    public var bid: SIMD4<Float> = [0.15, 0.80, 0.55, 1]
    public var ask: SIMD4<Float> = [0.93, 0.27, 0.33, 1]
    /// Shows prices along the bottom, sizes on the right edge, totals, and the mid price with the spread.
    public var showsLabels = true
    /// Shows the crosshair on hover (macOS) or drag.
    public var showsCrosshair = true

    public init() {}
}

extension ChartEffects {
    /// The depth chart's default look: a clear line and fill with a faint glow.
    public static let depth: ChartEffects = {
        var effects = ChartEffects.standard
        effects.set(.float(0.4), "line", "fillOpacity")
        effects.set(.float(0.65), "line", "fillFade")
        effects.set(.float(0.35), "glow", "intensity")
        effects.set(.float(9), "glow", "radius")
        effects.set(.float(1), "glow", "falloff")
        effects.set(.float(0.15), "live", "smoothing")
        return effects
    }()
}

/// Draws the cumulative bids and asks of an order book with Metal 4: step curves with area fill and glow.
///
/// Assign `book` as often as snapshots arrive. The levels of the old and the new book are merged once per snapshot
/// and uploaded; the vertex shader blends between the two, so a frame only updates uniforms. A chart at rest draws nothing.
@MainActor
public final class DepthChartRenderer {
    /// The newest book. The drawn curve eases to it over the "live" effect's `smoothing` seconds. Nil or empty clears the chart.
    public var book: OrderBookSnapshot? {
        didSet { if book != oldValue { core.update { $0.book = book; $0.bookID += 1 } } }
    }
    /// Price distance from the mid to each edge, as a fraction of the mid price: 0.01 shows ±1%. Nil fits the book.
    public var visibleRange: Double? {
        didSet { if visibleRange != oldValue { core.update { $0.visibleRange = visibleRange } } }
    }
    public var style = DepthChartStyle() { didSet { if style != oldValue { core.update { $0.style = style } } } }
    public var effects: ChartEffects = .depth { didSet { if effects != oldValue { core.update { $0.effects = effects } } } }

    /// Receives every drawn frame, for the labels.
    var frameState: DepthFrameState? {
        didSet { if frameState !== oldValue { core.update { $0.frameState = frameState } } }
    }

    /// Set when setup failed (for example on a GPU without Metal 4).
    public var setupError: String? { core.setupError }
    public var isReady: Bool { core.isReady }

    let core: DepthRenderCore
    private var displayLink: ChartDisplayLinkDriver?
    private var scale: CGFloat = 2

    public init() {
        core = DepthRenderCore()
    }

    init(pipelineCacheDirectory: URL?) {
        core = DepthRenderCore(pipelineCacheDirectory: pipelineCacheDirectory)
    }

    deinit {
        displayLink?.stop()
    }

    /// Renders the book offscreen and returns the image, without labels. Blocks until the GPU finishes.
    ///
    /// By default the book is drawn as it is. With `animated`, the frame is what a screen would show at `time` seconds:
    /// call it with rising times while changing `book` to render a video. `time` also drives the glow pulse.
    public func snapshot(width: Int, height: Int, scale: Float = 2, time: Double = 0, animated: Bool = false) -> CGImage? {
        core.snapshot(width: width, height: height, scale: scale, time: time, animated: animated)
    }
}

extension DepthChartRenderer: ChartLayerRenderer {
    func startDisplayLink(layer: CAMetalLayer, scale: CGFloat, maximumFPS: Int) {
        setScale(scale)
        if let displayLink, displayLink.layer === layer {
            displayLink.setMaximumFPS(maximumFPS)
            return
        }
        stopDisplayLink()
        core.configure(layer: layer)
        displayLink = ChartDisplayLinkDriver(core: core, layer: layer, maximumFPS: maximumFPS)
    }

    func stopDisplayLink() {
        displayLink?.stop()
        displayLink = nil
    }

    func setScale(_ scale: CGFloat) {
        guard scale != self.scale else { return }
        self.scale = scale
        core.update { $0.scale = Float(scale) }
    }
}
