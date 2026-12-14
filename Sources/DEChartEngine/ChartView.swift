import MetalKit
import SwiftUI

/// SwiftUI candlestick chart backed by a Metal view.
/// Drag to pan, pinch (or scroll vertically on macOS) to zoom, double-click / double-tap to jump back to live.
public struct ChartView: View {
    private let candles: [ChartCandle]
    private let style: ChartStyle
    @State private var viewport = ChartViewport()
    @State private var gestureStart: ChartViewport?

    public init(candles: [ChartCandle], style: ChartStyle = ChartStyle()) {
        self.candles = candles
        self.style = style
    }

    public var body: some View {
        GeometryReader { geo in
            MetalChartRepresentable(candles: candles, viewport: $viewport, style: style)
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            let start = gestureStart ?? viewport
                            gestureStart = start
                            var vp = start
                            let width = max(geo.size.width, 1)
                            vp.pan(byCandles: value.translation.width / width * vp.visibleCount, candleCount: candles.count)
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
                    viewport = ChartViewport(visibleCount: viewport.visibleCount)
                }
                .overlay(alignment: .trailing) { priceAxis }
        }
    }

    @ViewBuilder
    private var priceAxis: some View {
        let (lo, hi) = viewport.visibleRange(candleCount: candles.count)
        if let range = ChartViewport.priceRange(of: candles, lo: lo, hi: hi) {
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

#if os(macOS)
import AppKit

final class ChartMTKView: MTKView {
    var onScroll: ((CGFloat, CGFloat, CGFloat) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onScroll?(event.scrollingDeltaX, event.scrollingDeltaY, bounds.width)
    }
}

struct MetalChartRepresentable: NSViewRepresentable {
    var candles: [ChartCandle]
    @Binding var viewport: ChartViewport
    var style: ChartStyle

    func makeCoordinator() -> CandleRenderer { CandleRenderer() }

    func makeNSView(context: Context) -> ChartMTKView {
        let view = ChartMTKView(frame: .zero, device: nil)
        context.coordinator.attach(to: view)
        apply(to: view, renderer: context.coordinator)
        return view
    }

    func updateNSView(_ view: ChartMTKView, context: Context) {
        apply(to: view, renderer: context.coordinator)
    }

    private func apply(to view: ChartMTKView, renderer: CandleRenderer) {
        renderer.candles = candles
        renderer.viewport = viewport
        renderer.style = style
        let binding = $viewport
        let count = candles.count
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
    var candles: [ChartCandle]
    @Binding var viewport: ChartViewport
    var style: ChartStyle

    func makeCoordinator() -> CandleRenderer { CandleRenderer() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: nil)
        context.coordinator.attach(to: view)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.candles = candles
        context.coordinator.viewport = viewport
        context.coordinator.style = style
    }
}
#endif
