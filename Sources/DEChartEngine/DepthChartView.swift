import MetalKit
import QuartzCore
import SwiftUI

/// The cumulative bids and asks of an order book, drawn on the GPU and updated live.
///
/// Hover (macOS) or drag to read both sides of the book at the same distance from the mid price, pinch or scroll to zoom
/// the price range around it, double-click or double-tap to fit the book again.
///
/// ```swift
/// DepthChartView(book: book, effects: ChartPreset.neon.effects)
/// ```
public struct DepthChartView: View {
    private let book: OrderBookSnapshot?
    private let style: DepthChartStyle
    private let effects: ChartEffects
    private let externalRange: Binding<Double?>?
    @State private var internalRange: Double?
    @State private var frameState = DepthFrameState()
    @State private var pointer = CrosshairState()
    @State private var magnifyStart: Double?
    @State private var spoken = DepthSpokenValue()

    /// - Parameters:
    ///   - book: the newest snapshot; the chart eases to it. Nil or an empty book clears the chart.
    ///   - style: side colors, background and labels.
    ///   - effects: the same settings a `ChartView` takes. The depth chart uses "line" (width and fill), "glow", "grid" and
    ///     "live" (`smoothing` for the curve, `axisSmoothing` for the axes). The line and glow colors come from `style`.
    ///   - visibleRange: the price distance from the mid to each edge as a fraction of the mid price (0.01 shows ±1%).
    ///     Nil fits the book. Without a binding the view keeps its own zoom.
    public init(book: OrderBookSnapshot?, style: DepthChartStyle = DepthChartStyle(), effects: ChartEffects = .depth,
                visibleRange: Binding<Double?>? = nil) {
        self.book = book
        self.style = style
        self.effects = effects
        self.externalRange = visibleRange
    }

    private var range: Double? { externalRange?.wrappedValue ?? internalRange }

    private func setRange(_ value: Double?) {
        if let externalRange { externalRange.wrappedValue = value } else { internalRange = value }
    }

    public var body: some View {
        MetalDepthRepresentable(book: book, visibleRange: range, style: style, effects: effects, frameState: frameState) { delta in
            if let current = currentRange { setRange(DepthZoom.range(current, zoomedBy: exp(delta * 0.01))) }
        }
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { pointer.location = $0.location }
                .onEnded { _ in pointer.location = nil }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    guard let start = magnifyStart ?? currentRange else { return }
                    magnifyStart = start
                    setRange(DepthZoom.range(start, zoomedBy: value.magnification))
                }
                .onEnded { _ in magnifyStart = nil }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { setRange(nil) })
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): pointer.location = location
            case .ended: pointer.location = nil
            }
        }
        .overlay {
            if style.showsLabels || style.showsCrosshair {
                LiveDepthOverlay(state: frameState, pointer: pointer, style: style)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Order book depth")
        .accessibilityValue(spokenValue)
    }

    /// What VoiceOver reads. It comes from the given book, not from the drawn frame, which is always a little behind.
    var spokenValue: String { spoken.text(for: book) }

    /// The range on screen, which is the fitted one until the first zoom.
    private var currentRange: Double? {
        if let range { return range }
        guard let frame = frameState.frame, frame.center != 0 else { return nil }
        return (frame.priceMax - frame.priceMin) / 2 / abs(frame.center)
    }
}

enum DepthZoom {
    /// The range after magnifying by `factor`, kept between 0.00001% and 100% of the mid price.
    static func range(_ range: Double, zoomedBy factor: Double) -> Double {
        guard range.isFinite, range > 0, factor.isFinite, factor > 0 else { return range }
        return min(max(range / factor, 1e-7), 1)
    }
}

/// Describes a book for VoiceOver, once per book: the view's body also runs for every step of a zoom.
@MainActor
final class DepthSpokenValue {
    private var book: OrderBookSnapshot?
    private var text = "No data"
    private(set) var descriptions = 0

    func text(for book: OrderBookSnapshot?) -> String {
        guard book != self.book else { return text }
        self.book = book
        text = book.map { DepthBook($0).summary } ?? "No data"
        descriptions += 1
        return text
    }
}

/// Follows the render thread: redraws when the picture or the pointer moved, never on a timer.
private struct LiveDepthOverlay: View {
    let state: DepthFrameState
    let pointer: CrosshairState
    let style: DepthChartStyle
    @State private var revision = 0

    var body: some View {
        let _ = revision
        GeometryReader { geo in
            if let frame = state.frame {
                DepthOverlay(frame: frame, style: style, size: geo.size, pointer: style.showsCrosshair ? pointer.location : nil)
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            state.observe { revision &+= 1 }
            revision &+= 1 // pick up a frame drawn before this view started observing
        }
        .onDisappear { state.observe(nil) }
    }
}

#if os(macOS)
struct MetalDepthRepresentable: NSViewRepresentable {
    var book: OrderBookSnapshot?
    var visibleRange: Double?
    var style: DepthChartStyle
    var effects: ChartEffects
    var frameState: DepthFrameState
    var onZoom: (Double) -> Void

    func makeCoordinator() -> DepthChartRenderer { DepthChartRenderer() }

    func makeNSView(context: Context) -> ChartLayerView {
        let view = ChartLayerView(renderer: context.coordinator)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ChartLayerView, context: Context) {
        apply(to: context.coordinator)
        view.onScroll = { _, dy, _ in if dy != 0 { onZoom(Double(dy)) } }
    }

    static func dismantleNSView(_ view: ChartLayerView, coordinator: DepthChartRenderer) {
        coordinator.stopDisplayLink()
    }
}
#else
struct MetalDepthRepresentable: UIViewRepresentable {
    var book: OrderBookSnapshot?
    var visibleRange: Double?
    var style: DepthChartStyle
    var effects: ChartEffects
    var frameState: DepthFrameState
    var onZoom: (Double) -> Void

    func makeCoordinator() -> DepthChartRenderer { DepthChartRenderer() }

    func makeUIView(context: Context) -> ChartLayerView {
        let view = ChartLayerView(renderer: context.coordinator)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: ChartLayerView, context: Context) { apply(to: context.coordinator) }

    static func dismantleUIView(_ view: ChartLayerView, coordinator: DepthChartRenderer) {
        coordinator.stopDisplayLink()
    }
}
#endif

extension MetalDepthRepresentable {
    @MainActor func apply(to renderer: DepthChartRenderer) {
        renderer.frameState = frameState
        renderer.style = style
        renderer.effects = effects
        renderer.visibleRange = visibleRange
        renderer.book = book
    }
}
