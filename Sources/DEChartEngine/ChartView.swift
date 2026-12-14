import MetalKit
import SwiftUI

/// SwiftUI chart backed by a Metal view: candles, a line series, or both, with line effects.
/// Drag to pan, pinch (or scroll vertically on macOS) to zoom, double-click / double-tap to jump back to live.
public struct ChartView: View {
    private let candles: [ChartCandle]
    private let lineValues: [Double]?
    private let series: ChartSeries
    private let effects: ChartEffects
    private let style: ChartStyle
    @State private var internalViewport = ChartViewport()
    @State private var gestureStart: ChartViewport?
    private let externalViewport: Binding<ChartViewport>?

    /// Creates a chart whose pan/zoom state is kept inside the view.
    /// - Parameters:
    ///   - lineValues: values for the line series, aligned with `candles`. `nil` uses the candle closes.
    ///   - series: which series to draw.
    ///   - effects: line appearance and effect settings.
    public init(candles: [ChartCandle], lineValues: [Double]? = nil, series: ChartSeries = .candles,
                effects: ChartEffects = .standard, style: ChartStyle = ChartStyle()) {
        self.candles = candles
        self.lineValues = lineValues
        self.series = series
        self.effects = effects
        self.style = style
        self.externalViewport = nil
    }

    /// Creates a chart whose pan/zoom state is stored in `viewport`, so the caller can read or change it.
    public init(candles: [ChartCandle], viewport: Binding<ChartViewport>, lineValues: [Double]? = nil,
                series: ChartSeries = .candles, effects: ChartEffects = .standard, style: ChartStyle = ChartStyle()) {
        self.candles = candles
        self.lineValues = lineValues
        self.series = series
        self.effects = effects
        self.style = style
        self.externalViewport = viewport
    }

    private var viewport: ChartViewport {
        get { externalViewport?.wrappedValue ?? internalViewport }
        nonmutating set {
            if let externalViewport { externalViewport.wrappedValue = newValue } else { internalViewport = newValue }
        }
    }

    private var sampleCount: Int { max(candles.count, lineValues?.count ?? 0) }

    public var body: some View {
        GeometryReader { geo in
            MetalChartRepresentable(content: content, viewport: viewportBinding, count: sampleCount)
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            let start = gestureStart ?? viewport
                            gestureStart = start
                            var vp = start
                            let width = max(geo.size.width, 1)
                            vp.pan(byCandles: value.translation.width / width * vp.visibleCount, candleCount: sampleCount)
                            viewport = vp
                        }
                        .onEnded { _ in gestureStart = nil }
                )
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { value in
                            let start = gestureStart ?? viewport
                            gestureStart = start
                            var vp = start
                            vp.zoom(by: value.magnification)
                            viewport = vp
                        }
                        .onEnded { _ in gestureStart = nil }
                )
                .onTapGesture(count: 2) {
                    resetToLive()
                }
                .overlay(alignment: .trailing) {
                    if style.showsPriceLabels { priceAxis }
                }
        }
    }

    private var content: ChartContent {
        ChartContent(candles: candles, lineValues: lineValues, series: series, effects: effects, style: style)
    }

    private var viewportBinding: Binding<ChartViewport> {
        Binding(get: { viewport }, set: { viewport = $0 })
    }

    /// Jumps back to following the newest sample, keeping the current zoom.
    private func resetToLive() {
        viewport = ChartViewport(visibleCount: viewport.visibleCount)
    }

    @ViewBuilder
    private var priceAxis: some View {
        let (lo, hi) = viewport.visibleRange(candleCount: sampleCount)
        let line = series.contains(.line) ? (lineValues ?? candles.map(\.close)) : nil
        if let range = ChartViewport.valueRange(candles: series.contains(.candles) ? candles : [], line: line, lo: lo, hi: hi) {
            VStack(alignment: .trailing) {
                Text(range.max, format: .number.precision(.significantDigits(6)))
                Spacer()
                Text((range.max + range.min) / 2, format: .number.precision(.significantDigits(6)))
                Spacer()
                Text(range.min, format: .number.precision(.significantDigits(6)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(6)
            .allowsHitTesting(false)
        }
    }
}

/// Everything the renderer draws, passed through the representable as one value.
struct ChartContent {
    var candles: [ChartCandle]
    var lineValues: [Double]?
    var series: ChartSeries
    var effects: ChartEffects
    var style: ChartStyle

    @MainActor func apply(to renderer: ChartRenderer, viewport: ChartViewport) {
        if renderer.candles != candles { renderer.candles = candles }
        if renderer.lineValues != lineValues { renderer.lineValues = lineValues }
        renderer.series = series
        renderer.effects = effects
        renderer.style = style
        renderer.viewport = viewport
    }
}

#if os(macOS)
import AppKit

final class ChartMTKView: MTKView {
    var onScroll: ((CGFloat, CGFloat, CGFloat) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onScroll?(event.scrollingDeltaX, event.scrollingDeltaY, bounds.width)
    }
}

struct MetalChartRepresentable: NSViewRepresentable {
    var content: ChartContent
    @Binding var viewport: ChartViewport
    var count: Int

    func makeCoordinator() -> ChartRenderer { ChartRenderer() }

    func makeNSView(context: Context) -> ChartMTKView {
        let view = ChartMTKView(frame: .zero, device: nil)
        context.coordinator.attach(to: view)
        apply(to: view, renderer: context.coordinator)
        return view
    }

    func updateNSView(_ view: ChartMTKView, context: Context) {
        apply(to: view, renderer: context.coordinator)
    }

    private func apply(to view: ChartMTKView, renderer: ChartRenderer) {
        content.apply(to: renderer, viewport: viewport)
        let binding = $viewport
        let count = count
        view.onScroll = { dx, dy, width in
            var vp = binding.wrappedValue
            if abs(dy) > abs(dx) {
                vp.zoom(by: 1 + Double(dy) * 0.01)
            } else if width > 0 {
                vp.pan(byCandles: Double(dx) / Double(width) * vp.visibleCount, candleCount: count)
            }
            binding.wrappedValue = vp
        }
    }
}
#else
import UIKit

struct MetalChartRepresentable: UIViewRepresentable {
    var content: ChartContent
    @Binding var viewport: ChartViewport
    var count: Int

    func makeCoordinator() -> ChartRenderer { ChartRenderer() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: nil)
        context.coordinator.attach(to: view)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        content.apply(to: context.coordinator, viewport: viewport)
    }
}
#endif
