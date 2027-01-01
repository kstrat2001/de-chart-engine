import MetalKit
import QuartzCore
import SwiftUI

/// SwiftUI chart backed by a Metal view: candles, a line series, or both, with line effects.
/// Drag to pan, pinch (or scroll vertically on macOS) to zoom, double-click / double-tap to jump back to live.
public struct ChartView: View {
    private let candles: [ChartCandle]
    private let candleBuffer: ChartCandleBuffer?
    private let candleVersion: UInt64
    private let lineValues: [Double]?
    private let series: ChartSeries
    private let effects: ChartEffects
    private let style: ChartStyle
    private let title: String?
    private let priceLines: [ChartPriceLine]
    private let onCrosshairChange: ((ChartCrosshairPoint?) -> Void)?
    private let onFirstFramePresented: (@MainActor @Sendable () -> Void)?
    private let onRendererReady: (@MainActor @Sendable (ChartShaderDiagnostics) -> Void)?
    @State private var internalViewport = ChartViewport()
    // Each gesture keeps its own anchor, so ending one while the other is still active doesn't re-anchor it.
    @State private var dragStart: (viewport: ChartViewport, x: CGFloat)?
    @State private var magnifyStart: ChartViewport?
    /// Goes back to false also when the system cancels the pinch, which ends without `onEnded`.
    @GestureState private var isPinching = false
    @State private var priceStretch: PriceStretch?
    @State private var liveState = ChartLiveState()
    @State private var crosshairState = CrosshairState()
    @Environment(\.dynamicTypeSize) private var typeSize
    private let externalViewport: Binding<ChartViewport>?
    private var shaders: [ChartShader] = []
    private var onShaderStatusChange: (@MainActor ([ChartShaderStatus]) -> Void)?
    /// Set through orderBook(_:).
    var orderBookHistory: OrderBookHistory?

    /// Creates a chart whose pan/zoom state is kept inside the view.
    /// - Parameters:
    ///   - lineValues: values for the line series, aligned with `candles`. `nil` uses the candle closes.
    ///   - series: which series to draw.
    ///   - effects: line appearance and effect settings.
    ///   - style: candle, volume and label appearance.
    ///   - title: optional label shown at the start of the OHLCV readout bar (e.g. `"BTC · 1m"`).
    ///   - onCrosshairChange: called when the hovered candle or pointer price changes.
    public init(candles: [ChartCandle], lineValues: [Double]? = nil, series: ChartSeries = .candles,
                effects: ChartEffects = .standard, style: ChartStyle = ChartStyle(),
                title: String? = nil, priceLines: [ChartPriceLine] = [], onCrosshairChange: ((ChartCrosshairPoint?) -> Void)? = nil,
                onFirstFramePresented: (@MainActor @Sendable () -> Void)? = nil,
                onRendererReady: (@MainActor @Sendable (ChartShaderDiagnostics) -> Void)? = nil) {
        self.candles = candles
        self.candleBuffer = nil
        self.candleVersion = 0
        self.lineValues = lineValues
        self.series = series
        self.effects = effects
        self.style = style
        self.title = title
        self.priceLines = priceLines
        self.onCrosshairChange = onCrosshairChange
        self.onFirstFramePresented = onFirstFramePresented
        self.onRendererReady = onRendererReady
        self.externalViewport = nil
    }

    /// Creates a chart whose pan/zoom state is stored in `viewport`, so the caller can read or change it.
    public init(candles: [ChartCandle], viewport: Binding<ChartViewport>, lineValues: [Double]? = nil,
                series: ChartSeries = .candles, effects: ChartEffects = .standard, style: ChartStyle = ChartStyle(),
                title: String? = nil, priceLines: [ChartPriceLine] = [], onCrosshairChange: ((ChartCrosshairPoint?) -> Void)? = nil,
                onFirstFramePresented: (@MainActor @Sendable () -> Void)? = nil,
                onRendererReady: (@MainActor @Sendable (ChartShaderDiagnostics) -> Void)? = nil) {
        self.candles = candles
        self.candleBuffer = nil
        self.candleVersion = 0
        self.lineValues = lineValues
        self.series = series
        self.effects = effects
        self.style = style
        self.title = title
        self.priceLines = priceLines
        self.onCrosshairChange = onCrosshairChange
        self.onFirstFramePresented = onFirstFramePresented
        self.onRendererReady = onRendererReady
        self.externalViewport = viewport
    }

    /// Creates a chart backed by a zero-copy `ChartCandleBuffer`. Pass the buffer's current `version` so
    /// SwiftUI updates only when the buffer changes, without copying the candle array.
    public init(candleBuffer: ChartCandleBuffer, version: UInt64, lineValues: [Double]? = nil,
                series: ChartSeries = .candles, effects: ChartEffects = .standard, style: ChartStyle = ChartStyle(),
                title: String? = nil, priceLines: [ChartPriceLine] = [], onCrosshairChange: ((ChartCrosshairPoint?) -> Void)? = nil,
                onFirstFramePresented: (@MainActor @Sendable () -> Void)? = nil,
                onRendererReady: (@MainActor @Sendable (ChartShaderDiagnostics) -> Void)? = nil) {
        self.candles = []
        self.candleBuffer = candleBuffer
        self.candleVersion = version
        self.lineValues = lineValues
        self.series = series
        self.effects = effects
        self.style = style
        self.title = title
        self.priceLines = priceLines
        self.onCrosshairChange = onCrosshairChange
        self.onFirstFramePresented = onFirstFramePresented
        self.onRendererReady = onRendererReady
        self.externalViewport = nil
    }

    /// Creates a chart backed by a zero-copy `ChartCandleBuffer` with an external `viewport` binding.
    public init(candleBuffer: ChartCandleBuffer, version: UInt64, viewport: Binding<ChartViewport>,
                lineValues: [Double]? = nil, series: ChartSeries = .candles, effects: ChartEffects = .standard,
                style: ChartStyle = ChartStyle(), title: String? = nil, priceLines: [ChartPriceLine] = [],
                onCrosshairChange: ((ChartCrosshairPoint?) -> Void)? = nil,
                onFirstFramePresented: (@MainActor @Sendable () -> Void)? = nil,
                onRendererReady: (@MainActor @Sendable (ChartShaderDiagnostics) -> Void)? = nil) {
        self.candles = []
        self.candleBuffer = candleBuffer
        self.candleVersion = version
        self.lineValues = lineValues
        self.series = series
        self.effects = effects
        self.style = style
        self.title = title
        self.priceLines = priceLines
        self.onCrosshairChange = onCrosshairChange
        self.onFirstFramePresented = onFirstFramePresented
        self.onRendererReady = onRendererReady
        self.externalViewport = viewport
    }

    /// Adds custom effects, drawn over the finished chart in this order. Their values come from the chart's `effects`
    /// (see `ChartEffects.adding`). `onStatusChange` reports when a shader is ready or why it can't be used.
    /// Labels, the crosshair and other overlays are SwiftUI views above the chart, so effects don't change them.
    public func chartShaders(_ shaders: [ChartShader], onStatusChange: (@MainActor ([ChartShaderStatus]) -> Void)? = nil) -> ChartView {
        var view = self
        view.shaders = shaders
        view.onShaderStatusChange = onStatusChange
        return view
    }

    private var viewport: ChartViewport {
        get { externalViewport?.wrappedValue ?? internalViewport }
        nonmutating set {
            if let externalViewport { externalViewport.wrappedValue = newValue } else { internalViewport = newValue }
        }
    }

    private var sampleCount: Int { max(candleBuffer?.count ?? candles.count, lineValues?.count ?? 0) }

    public var body: some View {
        GeometryReader { geo in
            let showsTime = style.showsTimeLabels && effects.isEnabled("grid")
            let layout = ChartLayout(size: geo.size, style: style, showsTime: showsTime, priceTexts: priceTexts(height: geo.size.height), typeSize: typeSize)
            let plot = layout.plot, gutter = layout.gutter
            let priceStripWidth: CGFloat = !style.showsPriceLabels ? 0 : gutter.width > 0 ? max(gutter.width, 44) : 64
            MetalChartRepresentable(content: content, viewport: viewportBinding, count: sampleCount)
                .frame(width: plot.width, height: plot.height)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .background(style.axisPlacement == .outside ? style.backgroundColor : .clear)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    resetToLive()
                }
                .overlay {
                    // Equatable, so effect changes other than the grid toggle don't rebuild the labels.
                    if effects.isEnabled("live") && effects.float("live", "axisSmoothing") > 0 {
                        // Follows the render thread's eased price range, redrawing only when its snapshot changes,
                        // so labels move with the grid and an idle chart does no per-frame work.
                        LiveAxisLabels(candles: candles, candleBuffer: candleBuffer, candleVersion: candleVersion,
                                       lineValues: lineValues, series: series, viewport: viewport, size: plot, gutter: gutter,
                                       showsPrice: style.showsPriceLabels,
                                       showsTime: showsTime, showsTag: effects.bool("live", "label"), liveState: liveState)
                    } else {
                        AxisLabels(candles: candles, candleBuffer: candleBuffer, candleVersion: candleVersion,
                                   lineValues: lineValues, series: series, viewport: viewport, size: plot, gutter: gutter,
                                   showsPrice: style.showsPriceLabels,
                                   showsTime: showsTime)
                            .equatable()
                    }
                }
                .overlay {
                    if !priceLines.isEmpty {
                        PriceLinesOverlay(
                            lines: priceLines,
                            candles: candles,
                            candleBuffer: candleBuffer,
                            lineValues: lineValues,
                            series: series,
                            viewport: viewport,
                            size: plot,
                            gutter: gutter,
                            style: style,
                            showsPriceLabels: style.showsPriceLabels,
                            liveState: liveState,
                            background: style.background,
                            showsLivePriceLabel: effects.isEnabled("live") && effects.bool("live", "label")
                        )
                    }
                }
                .overlay {
                    if effects.isEnabled("live") && effects.bool("live", "label") {
                        LastPriceLabel(state: liveState, size: plot, gutter: gutter, up: style.up, down: style.down)
                    }
                }
                .overlay {
                    if style.showsCrosshair && effects.isEnabled("crosshair") {
                        CrosshairOverlay(
                            candles: candles, candleBuffer: candleBuffer, lineValues: lineValues, series: series,
                            viewport: viewport, size: plot, gutter: gutter, style: style, effects: effects,
                            liveState: liveState, crosshairState: crosshairState,
                            title: title, onCrosshairChange: onCrosshairChange
                        )
                    }
                }
                .overlay {
                    if let orderBookHistory, effects.isEnabled("heatmap") {
                        OrderBookReadout(
                            history: orderBookHistory, candles: candles, candleBuffer: candleBuffer, candleVersion: candleVersion, sampleCount: sampleCount,
                            viewport: viewport, size: plot, effects: effects,
                            showsPointer: style.showsCrosshair && effects.isEnabled("crosshair") && effects.bool("crosshair", "readout"),
                            liveState: liveState, crosshairState: crosshairState
                        )
                    }
                }
                .overlay(alignment: .trailing) {
                    if style.showsPriceLabels {
                        Color.clear
                            .frame(width: priceStripWidth)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                var vp = viewport
                                vp.resetPriceScale()
                                viewport = vp
                            }
                    }
                }
                // Around everything, so a pinch also counts with one finger on the prices.
                #if os(iOS)
                .gesture(OneFingerPan { drag(from: $0, by: $1, plot: plot, pricesFrom: geo.size.width - priceStripWidth) } onEnded: { endDrag() })
                #else
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { drag(from: $0.startLocation, by: $0.translation, plot: plot, pricesFrom: geo.size.width - priceStripWidth) }
                        .onEnded { _ in endDrag() }
                )
                #endif
                .simultaneousGesture(
                    MagnifyGesture()
                        .updating($isPinching) { _, isPinching, _ in isPinching = true }
                        .onChanged { value in
                            guard !crosshairState.isHeld else { return magnifyStart = nil }
                            let start = magnifyStart ?? viewport
                            magnifyStart = start
                            var vp = start
                            vp.zoom(by: value.magnification)
                            viewport = vp
                        }
                        .onEnded { _ in magnifyStart = nil }
                )
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        crosshairState.location = location
                    case .ended:
                        crosshairState.location = nil
                    }
                }
                #if os(iOS)
                .gesture(CrosshairHold(state: crosshairState, isEnabled: style.showsCrosshair && effects.isEnabled("crosshair")))
                #endif
        }
        .onChange(of: isPinching) { _, isPinching in if !isPinching { magnifyStart = nil } }
        .onChange(of: viewport.lostItsCandles, initial: true) { _, lost in if lost { viewport = viewport } }
    }

    private var content: ChartContent {
        ChartContent(candles: candles, candleBuffer: candleBuffer, candleVersion: candleVersion,
                     lineValues: lineValues, series: series, effects: effects, style: style, liveState: liveState, orderBook: orderBookHistory,
                     onFirstFramePresented: onFirstFramePresented, onRendererReady: onRendererReady,
                     shaders: shaders, onShaderStatusChange: onShaderStatusChange)
    }

    /// Scrolls the chart, or stretches the prices if it began on them.
    private func drag(from start: CGPoint, by translation: CGSize, plot: CGSize, pricesFrom: CGFloat) {
        guard !crosshairState.isHeld, magnifyStart == nil else { return endDrag() }
        var vp = viewport
        if priceStretch != nil || dragStart == nil && start.x > pricesFrom {
            guard let stretch = priceStretch ?? currentPriceRange().map({ PriceStretch(range: $0, from: translation.height) }) else { return }
            priceStretch = stretch
            vp.scalePriceAxis(by: stretch.factor(at: translation.height), around: stretch.range)
        } else {
            // From where the drag was noticed, so the chart doesn't jump by the distance before that.
            let from = dragStart ?? (viewport, translation.width)
            dragStart = from
            vp = from.viewport
            vp.pan(byCandles: (translation.width - from.x) / max(plot.width, 1) * vp.visibleCount, candleCount: sampleCount)
        }
        viewport = vp
    }

    private func endDrag() {
        dragStart = nil
        priceStretch = nil
    }

    /// The live price and the ends of the price axis, as their labels write them.
    private func priceTexts(height: CGFloat) -> [String] {
        let latest = candleBuffer?.last ?? candles.last
        let range = currentPriceRange()
        let step = range.map { GridTicks.niceStep(span: $0.max - $0.min, targetCount: GridAxes.priceTickCount(height: height)) } ?? 1
        let axisDigits = max(0, Int(-floor(log10(step) + 1e-9)))
        let digits = GridTicks.priceDigits(style: style, candle: lineValues == nil ? latest : nil, axisDigits: axisDigits)
        var texts = [range?.min, range?.max].compactMap { $0.map { ChartCrosshair.formatPrice($0, digits: axisDigits) } }
        if let price = lineValues?.last ?? latest?.close { texts.append(ChartCrosshair.formatPrice(price, digits: digits)) }
        return texts
    }

    private func currentPriceRange() -> (min: Double, max: Double)? {
        if let manual = viewport.manualPriceRange,
           ChartViewport.isValidPriceRange(min: manual.lowerBound, max: manual.upperBound) {
            return (manual.lowerBound, manual.upperBound)
        }
        if let lo = liveState.snapshot.axisMin, let hi = liveState.snapshot.axisMax,
           ChartViewport.isValidPriceRange(min: lo, max: hi) {
            return (lo, hi)
        }
        let (lo, hi) = viewport.visibleRange(candleCount: sampleCount)
        if let candleBuffer {
            return candleBuffer.withCandles { ChartViewport.displayRange(candles: $0, lineValues: lineValues, series: series, lo: lo, hi: hi) }
        }
        return ChartViewport.displayRange(candles: candles, lineValues: lineValues, series: series, lo: lo, hi: hi)
    }

    private var viewportBinding: Binding<ChartViewport> {
        Binding(get: { viewport }, set: { viewport = $0 })
    }

    /// Jumps back to following the newest sample, keeping the current zoom.
    private func resetToLive() {
        viewport = ChartViewport(visibleCount: viewport.visibleCount)
    }
}

/// Axis labels that follow the render thread's eased price range. Redraws only when ChartLiveState reports a
/// change (a new price, or the axis still easing), never on a timer.
struct LiveAxisLabels: View {
    let candles: [ChartCandle]
    var candleBuffer: ChartCandleBuffer? = nil
    var candleVersion: UInt64 = 0
    let lineValues: [Double]?
    let series: ChartSeries
    let viewport: ChartViewport
    let size: CGSize
    var gutter: CGSize = .zero
    let showsPrice: Bool
    let showsTime: Bool
    var showsTag = false
    let liveState: ChartLiveState
    @State private var revision = 0
    @State private var cache = AxisCache()

    var body: some View {
        let _ = revision
        let drawn = liveState.snapshot
        AxisLabels(candles: candles, candleBuffer: candleBuffer, candleVersion: candleVersion,
                   lineValues: lineValues, series: series, viewport: viewport, size: size, gutter: gutter,
                   showsPrice: showsPrice, showsTime: showsTime, axisMin: drawn.axisMin, axisMax: drawn.axisMax,
                   tagFraction: showsTag && drawn.isVisible ? drawn.yFraction : nil, cache: cache)
            .background(LiveStateObserver(state: liveState, revision: $revision))
    }
}

/// Memoizes GridAxes.make for the axis labels by its inputs.
final class AxisCache {
    private struct Key: Equatable {
        var range: (Double, Double)?
        var lo: Double
        var hi: Double
        var size: CGSize
        var series: ChartSeries
        var bufferID: ObjectIdentifier?
        var bufferVersion: UInt64
        var candles: [ChartCandle]
        var lineValues: [Double]?

        static func == (a: Key, b: Key) -> Bool {
            guard a.range?.0 == b.range?.0 && a.range?.1 == b.range?.1 && a.lo == b.lo && a.hi == b.hi && a.size == b.size
                    && a.series == b.series && a.lineValues == b.lineValues else { return false }
            if a.bufferID != nil || b.bufferID != nil {
                return a.bufferID == b.bufferID && a.bufferVersion == b.bufferVersion
            }
            return a.candles == b.candles
        }
    }
    private var key: Key?
    private var value: GridAxes?
    private(set) var computations = 0

    fileprivate func axes(range: (min: Double, max: Double)?, candles: [ChartCandle], candleBuffer: ChartCandleBuffer? = nil,
                          candleVersion: UInt64 = 0, lineValues: [Double]?, series: ChartSeries,
                          lo: Double, hi: Double, size: CGSize, viewport: ChartViewport) -> GridAxes? {
        let k = Key(
            range: range.map { ($0.min, $0.max) },
            lo: lo, hi: hi, size: size, series: series,
            bufferID: candleBuffer.map(ObjectIdentifier.init),
            bufferVersion: candleVersion,
            candles: candleBuffer == nil ? candles : [],
            lineValues: lineValues
        )
        if let key, key == k { return value }
        computations += 1
        key = k
        if let candleBuffer {
            value = candleBuffer.withCandles { c in
                range.map { GridAxes.make(range: $0, candles: c, lo: lo, hi: hi, size: size) }
                    ?? GridAxes.make(candles: c, lineValues: lineValues, series: series, viewport: viewport, size: size)
            }
        } else {
            value = range.map { GridAxes.make(range: $0, candles: candles, lo: lo, hi: hi, size: size) }
                ?? GridAxes.make(candles: candles, lineValues: lineValues, series: series, viewport: viewport, size: size)
        }
        return value
    }
}

/// Price labels on the right edge and time labels along the bottom, placed from the same
/// ticks the renderer uses for the grid.
struct AxisLabels: View, Equatable {
    let candles: [ChartCandle]
    var candleBuffer: ChartCandleBuffer? = nil
    var candleVersion: UInt64 = 0
    let lineValues: [Double]?
    let series: ChartSeries
    let viewport: ChartViewport
    let size: CGSize
    var gutter: CGSize = .zero
    let showsPrice: Bool
    let showsTime: Bool
    /// The price range the renderer drew, which may still be easing. Without it the labels use the target range.
    var axisMin: Double? = nil
    var axisMax: Double? = nil
    /// Where the live price is drawn, 0 at the bottom and 1 at the top.
    var tagFraction: Double? = nil
    /// Optional memo for the axes computation.
    var cache: AxisCache? = nil

    nonisolated static func == (a: AxisLabels, b: AxisLabels) -> Bool {
        guard a.lineValues == b.lineValues && a.series == b.series && a.viewport == b.viewport
                && a.size == b.size && a.showsPrice == b.showsPrice && a.showsTime == b.showsTime
                && a.gutter == b.gutter && a.axisMin == b.axisMin && a.axisMax == b.axisMax && a.tagY == b.tagY else { return false }
        if a.candleBuffer != nil || b.candleBuffer != nil {
            return a.candleBuffer === b.candleBuffer && a.candleVersion == b.candleVersion
        }
        return a.candles == b.candles
    }

    /// In whole points, so most price changes leave the labels alone.
    nonisolated private var tagY: CGFloat? { tagFraction.map { (size.height * (1 - $0)).rounded() } }

    /// The prices to label: not at the edges, and not behind the live price.
    var shownPrices: [GridTicks.PriceTick] { axes.map(shownPrices) ?? [] }

    private func shownPrices(_ axes: GridAxes) -> [GridTicks.PriceTick] {
        let bottom: CGFloat = showsTime && axes.time != nil && gutter.height == 0 ? 24 : 8
        return axes.price.ticks.filter { tick in
            let y = size.height * (1 - axes.yFraction(tick.value))
            if let tagY, abs(y - tagY) < 16 { return false }
            return y > 8 && y < size.height - bottom
        }
    }

    private var axes: GridAxes? {
        let count = Swift.max(candleBuffer?.count ?? candles.count, lineValues?.count ?? 0)
        guard count > 0 else { return nil } // the drawn range is still the one of the market before
        let (lo, hi) = viewport.visibleRange(candleCount: count)
        if let min = axisMin, let max = axisMax {
            if let cache {
                return cache.axes(range: (min, max), candles: candles, candleBuffer: candleBuffer,
                                  candleVersion: candleVersion, lineValues: lineValues, series: series,
                                  lo: lo, hi: hi, size: size, viewport: viewport)
            }
            if let candleBuffer {
                return candleBuffer.withCandles { GridAxes.make(range: (min, max), candles: $0, lo: lo, hi: hi, size: size) }
            }
            return GridAxes.make(range: (min, max), candles: candles, lo: lo, hi: hi, size: size)
        }
        if let cache {
            return cache.axes(range: nil, candles: candles, candleBuffer: candleBuffer,
                              candleVersion: candleVersion, lineValues: lineValues, series: series,
                              lo: lo, hi: hi, size: size, viewport: viewport)
        }
        if let candleBuffer {
            return candleBuffer.withCandles { GridAxes.make(candles: $0, lineValues: lineValues, series: series, viewport: viewport, size: size) }
        }
        return GridAxes.make(candles: candles, lineValues: lineValues, series: series, viewport: viewport, size: size)
    }

    var body: some View {
        if let axes {
            ZStack(alignment: .topLeading) {
                if showsPrice {
                    ForEach(shownPrices(axes), id: \.value) { tick in
                        Text(axes.price.label(tick.value))
                            .fixedSize()
                            .frame(width: 90, alignment: .trailing)
                            .position(x: size.width + gutter.width - 51, y: size.height * (1 - axes.yFraction(tick.value)) - 1)
                    }
                }
                if showsTime, let time = axes.time {
                    ForEach(time.ticks, id: \.date) { tick in
                        let x = size.width * axes.xFraction(tick.index)
                        if x > (gutter.width > 0 ? 24 : 36) && x < size.width - (gutter.width > 0 ? 24 : 60) {
                            Text(tick.label)
                                .fontWeight(tick.isMajor ? .semibold : .regular)
                                .fixedSize()
                                .position(x: x, y: gutter.height > 0 ? size.height + gutter.height / 2 : size.height - 11)
                        }
                    }
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
        }
    }
}

/// The last price on the right edge, colored by direction. Reads the render thread's position every frame,
/// so it moves with the easing candle and price line.
struct LastPriceLabel: View {
    let state: ChartLiveState
    let size: CGSize
    var gutter: CGSize = .zero
    let up: SIMD4<Float>
    let down: SIMD4<Float>

    @State private var revision = 0

    var body: some View {
        // Redraws only when the render thread's snapshot changes, so an idle chart does no per-frame work.
        let _ = revision
        ZStack {
            LiveStateObserver(state: state, revision: $revision)
            let s = state.snapshot
            if s.isVisible {
                let c = s.isUp ? up : down
                Text(state.text)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .fixedSize() // one line, also with large text
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: 0.9),
                                in: RoundedRectangle(cornerRadius: 3))
                    .frame(width: 90, alignment: .trailing)
                    .position(x: size.width + gutter.width - 51, y: size.height * (1 - s.yFraction))
            }
        }
        .allowsHitTesting(false)
    }
}

/// Everything the renderer draws, passed through the representable as one value.
struct ChartContent {
    var candles: [ChartCandle]
    var candleBuffer: ChartCandleBuffer? = nil
    var candleVersion: UInt64 = 0
    var lineValues: [Double]?
    var series: ChartSeries
    var effects: ChartEffects
    var style: ChartStyle
    var liveState: ChartLiveState?
    var orderBook: OrderBookHistory?
    var onFirstFramePresented: (@MainActor @Sendable () -> Void)?
    var onRendererReady: (@MainActor @Sendable (ChartShaderDiagnostics) -> Void)?
    var shaders: [ChartShader] = []
    var onShaderStatusChange: (@MainActor ([ChartShaderStatus]) -> Void)?

    @MainActor func apply(to renderer: ChartRenderer, viewport: ChartViewport) {
        let recorder = ChartPerfMonitor.recorder
        let start = CACurrentMediaTime()
        let interval = ChartPerfMonitor.signposter.beginInterval("Update")
        defer {
            ChartPerfMonitor.signposter.endInterval("Update", interval)
            if recorder.isEnabled { recorder.update(CACurrentMediaTime() - start) }
        }
        if let candleBuffer {
            if renderer.candleBuffer !== candleBuffer {
                renderer.candleBuffer = candleBuffer
            } else {
                renderer.notifyCandleBufferChanged()
            }
        } else {
            let sameStorage = renderer.candles.count == candles.count && renderer.candles.withUnsafeBufferPointer { a in
                candles.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
            }
            if !sameStorage && renderer.candles != candles { renderer.candles = candles }
        }
        if renderer.lineValues != lineValues { renderer.lineValues = lineValues }
        renderer.series = series
        renderer.effects = effects
        renderer.style = style
        renderer.onShaderStatusChange = onShaderStatusChange
        renderer.shaders = shaders
        if renderer.liveState !== liveState { renderer.liveState = liveState }
        if renderer.orderBook !== orderBook { renderer.orderBook = orderBook }
        renderer.viewport = viewport
    }
}

#if os(macOS)
import AppKit

/// A layer-backed view whose CAMetalLayer the renderer draws into from its display-link thread.
final class ChartLayerView: NSView {
    let renderer: any ChartLayerRenderer
    var onScroll: ((CGFloat, CGFloat, CGFloat) -> Void)?
    private let metalLayer = CAMetalLayer()

    init(renderer: any ChartLayerRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override func scrollWheel(with event: NSEvent) {
        onScroll?(event.scrollingDeltaX, event.scrollingDeltaY, bounds.width)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDisplayLink()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    private var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func updateDrawableSize() {
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
        renderer.setScale(scale)
    }

    private func updateDisplayLink() {
        if let window {
            updateDrawableSize()
            renderer.startDisplayLink(layer: metalLayer, scale: scale, maximumFPS: window.screen?.maximumFramesPerSecond ?? 120)
        } else {
            renderer.stopDisplayLink()
        }
    }
}

struct MetalChartRepresentable: NSViewRepresentable {
    var content: ChartContent
    @Binding var viewport: ChartViewport
    var count: Int

    func makeCoordinator() -> ChartRenderer { ChartRenderer() }

    func makeNSView(context: Context) -> ChartLayerView {
        let renderer = context.coordinator
        renderer.onFirstFramePresented = content.onFirstFramePresented
        if let diag = renderer.shaderDiagnostics { content.onRendererReady?(diag) }
        let view = ChartLayerView(renderer: renderer)
        apply(to: view, renderer: renderer)
        return view
    }

    func updateNSView(_ view: ChartLayerView, context: Context) {
        apply(to: view, renderer: context.coordinator)
    }

    static func dismantleNSView(_ view: ChartLayerView, coordinator: ChartRenderer) {
        coordinator.stopDisplayLink()
    }

    private func apply(to view: ChartLayerView, renderer: ChartRenderer) {
        content.apply(to: renderer, viewport: viewport)
        let binding = $viewport
        let count = count
        view.onScroll = { dx, dy, width in
            var vp = binding.wrappedValue
            if abs(dy) > abs(dx) {
                // Exponential, so zoom in and out are symmetric and fast downward scrolls never give a factor <= 0.
                vp.zoom(by: exp(Double(dy) * 0.01))
            } else if width > 0 {
                vp.pan(byCandles: Double(dx) / Double(width) * vp.visibleCount, candleCount: count)
            }
            binding.wrappedValue = vp
        }
    }
}
#else
import UIKit

/// A view whose CAMetalLayer the renderer draws into from its display-link thread.
final class ChartLayerView: UIView {
    let renderer: any ChartLayerRenderer

    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    init(renderer: any ChartLayerRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var scale: CGFloat { window?.screen.scale ?? traitCollection.displayScale }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDrawableSize()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window {
            updateDrawableSize()
            renderer.startDisplayLink(layer: metalLayer, scale: scale, maximumFPS: window.screen.maximumFramesPerSecond)
        } else {
            renderer.stopDisplayLink()
        }
    }

    private func updateDrawableSize() {
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
        renderer.setScale(scale)
    }
}

struct MetalChartRepresentable: UIViewRepresentable {
    var content: ChartContent
    @Binding var viewport: ChartViewport
    var count: Int

    func makeCoordinator() -> ChartRenderer { ChartRenderer() }

    func makeUIView(context: Context) -> ChartLayerView {
        let renderer = context.coordinator
        renderer.onFirstFramePresented = content.onFirstFramePresented
        if let diag = renderer.shaderDiagnostics { content.onRendererReady?(diag) }
        let view = ChartLayerView(renderer: renderer)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: ChartLayerView, context: Context) {
        content.apply(to: context.coordinator, viewport: viewport)
    }

    static func dismantleUIView(_ view: ChartLayerView, coordinator: ChartRenderer) {
        coordinator.stopDisplayLink()
    }
}
#endif
