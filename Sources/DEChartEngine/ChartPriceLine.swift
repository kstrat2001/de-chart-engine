import Foundation
import simd
import SwiftUI

/// Horizontal price-level overlay drawn in sync with the chart's eased Y-axis (entry, liquidation, TP/SL, limit orders).
public struct ChartPriceLine: Identifiable, Equatable, Sendable {
    public let id: String
    public let price: Double
    /// Linear sRGB RGBA color in 0...1, matching ChartStyle.up / ChartStyle.down.
    public let color: SIMD4<Float>
    public let lineWidth: CGFloat
    /// Empty array draws a solid line; non-empty values draw a dashed line (e.g. [5, 4]).
    public let dashPattern: [CGFloat]
    /// Optional compact badge drawn along the left side of the line (e.g. "LONG 0.50  +$412" or "TP").
    public let tag: String?
    /// Optional custom text for the right-axis pill (e.g. "LIQ $92,400"). When nil and showsPricePill is true,
    /// the formatted price is shown.
    public let priceLabel: String?
    public let showsPricePill: Bool

    public init(
        id: String,
        price: Double,
        color: SIMD4<Float>,
        lineWidth: CGFloat = 1.0,
        dashPattern: [CGFloat] = [],
        tag: String? = nil,
        priceLabel: String? = nil,
        showsPricePill: Bool = true
    ) {
        self.id = id
        self.price = price
        self.color = color
        self.lineWidth = lineWidth
        self.dashPattern = dashPattern
        self.tag = tag
        self.priceLabel = priceLabel
        self.showsPricePill = showsPricePill
    }
}

/// Pure Y-axis coordinate projection for ChartPriceLine overlays.
public enum ChartPriceLineLayout {
    public struct PositionedLine: Equatable, Sendable {
        public let line: ChartPriceLine
        public let yFraction: Double
        public let y: CGFloat
    }

    /// Returns normalized vertical position in [0, 1] (0 at bottom, 1 at top) for price within [min, max].
    public static func yFraction(for price: Double, min: Double, max: Double) -> Double? {
        guard price.isFinite, min.isFinite, max.isFinite, max > min else { return nil }
        return (price - min) / (max - min)
    }

    /// Filters and projects lines into view coordinates (y = 0 at top, y = height at bottom).
    /// Off-screen lines outside [-margin, height + margin] are omitted.
    public static func visibleLines(
        _ lines: [ChartPriceLine],
        min: Double,
        max: Double,
        height: CGFloat,
        margin: CGFloat = 2
    ) -> [PositionedLine] {
        guard height > 0, min.isFinite, max.isFinite, max > min else { return [] }
        var out: [PositionedLine] = []
        out.reserveCapacity(lines.count)
        for line in lines {
            guard let frac = yFraction(for: line.price, min: min, max: max) else { continue }
            let y = height * CGFloat(1.0 - frac)
            guard y.isFinite, y >= -margin, y <= height + margin else { continue }
            out.append(PositionedLine(line: line, yFraction: frac, y: y))
        }
        return out
    }
}

/// Draws horizontal ChartPriceLine overlays in exact sync with the Metal renderer's eased price axis.
/// Redraws only when liveState publishes a new axis snapshot or lines change; never polls on a timer.
struct PriceLinesOverlay: View {
    let lines: [ChartPriceLine]
    let candles: [ChartCandle]
    var candleBuffer: ChartCandleBuffer? = nil
    let lineValues: [Double]?
    let series: ChartSeries
    let viewport: ChartViewport
    let size: CGSize
    let showsPriceLabels: Bool
    let liveState: ChartLiveState

    @State private var revision = 0
    @State private var observer: UUID?

    private var sampleCount: Int {
        max(candleBuffer?.count ?? candles.count, lineValues?.count ?? 0)
    }

    private func resolvedRange() -> (min: Double, max: Double)? {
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
            return candleBuffer.withCandles {
                ChartViewport.displayRange(candles: $0, lineValues: lineValues, series: series, lo: lo, hi: hi)
            }
        }
        return ChartViewport.displayRange(candles: candles, lineValues: lineValues, series: series, lo: lo, hi: hi)
    }

    var body: some View {
        let _ = revision
        Group {
            if !lines.isEmpty, size.width > 0, size.height > 0, let range = resolvedRange() {
                let positioned = ChartPriceLineLayout.visibleLines(
                    lines,
                    min: range.min,
                    max: range.max,
                    height: size.height
                )
                if !positioned.isEmpty {
                    let priceAxis = GridTicks.priceAxis(
                        min: range.min,
                        max: range.max,
                        targetCount: max(2, Int(size.height / 70))
                    )
                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, canvasSize in
                            for item in positioned {
                                let y = item.y.rounded() + 0.5
                                var path = Path()
                                path.move(to: CGPoint(x: 0, y: y))
                                path.addLine(to: CGPoint(x: canvasSize.width, y: y))
                                let c = item.line.color
                                let strokeColor = Color(
                                    .sRGB,
                                    red: Double(c.x),
                                    green: Double(c.y),
                                    blue: Double(c.z),
                                    opacity: Double(c.w)
                                )
                                let strokeStyle = StrokeStyle(
                                    lineWidth: max(0.5, item.line.lineWidth),
                                    dash: item.line.dashPattern
                                )
                                ctx.stroke(path, with: .color(strokeColor), style: strokeStyle)
                            }
                        }

                        ForEach(positioned, id: \.line.id) { item in
                            let c = item.line.color
                            let tint = Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: 0.92)
                            let clampedY = min(max(item.y, 11), max(11, size.height - 11))

                            if let tag = item.line.tag, !tag.isEmpty {
                                HStack(spacing: 0) {
                                    Text(tag)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            RoundedRectangle(cornerRadius: 3)
                                                .fill(tint.opacity(0.90))
                                        )
                                    Spacer(minLength: 0)
                                }
                                .padding(.leading, 8)
                                .frame(width: size.width, alignment: .leading)
                                .position(x: size.width / 2, y: clampedY)
                            }

                            if showsPriceLabels && item.line.showsPricePill {
                                let labelText = item.line.priceLabel ?? priceAxis.label(item.line.price)
                                if !labelText.isEmpty {
                                    HStack(spacing: 0) {
                                        Spacer(minLength: 0)
                                        Text(labelText)
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 3)
                                                    .fill(tint)
                                            )
                                    }
                                    .padding(.trailing, 6)
                                    .frame(width: size.width, alignment: .trailing)
                                    .position(x: size.width / 2, y: clampedY)
                                }
                            }
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            guard observer == nil else { return }
            observer = liveState.addObserver { revision &+= 1 }
            revision &+= 1
        }
        .onDisappear {
            if let observer { liveState.removeObserver(observer) }
            observer = nil
        }
    }
}
