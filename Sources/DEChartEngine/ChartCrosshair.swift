import CoreGraphics
import Foundation
import Observation
import SwiftUI
import simd

/// The data-space candle and cursor price under an active crosshair.
public struct ChartCrosshairPoint: Sendable, Equatable {
    /// Index of the snapped candle in `candles`.
    public var candleIndex: Int
    /// The snapped candle.
    public var candle: ChartCandle
    /// Price at the pointer's Y position.
    public var price: Double
    /// Horizontal fraction (0...1 from left) of the snapped candle's center.
    public var snappedXFraction: Double
    /// Vertical fraction (0...1 from bottom) of the pointer's Y position.
    public var yFraction: Double

    public var change: Double { candle.close - candle.open }
    public var changePercent: Double { candle.open != 0 ? (candle.close - candle.open) / candle.open * 100 : 0 }
    public var isUp: Bool { candle.close >= candle.open }

    public init(candleIndex: Int, candle: ChartCandle, price: Double, snappedXFraction: Double, yFraction: Double) {
        self.candleIndex = candleIndex
        self.candle = candle
        self.price = price
        self.snappedXFraction = snappedXFraction
        self.yFraction = yFraction
    }
}

/// Pure coordinate-mapping and formatting helpers for the chart crosshair and OHLCV readout.
public enum ChartCrosshair {
    /// Maps a point in view coordinates (origin top-left) to the nearest candle and cursor price.
    /// Returns `nil` when `candles` is empty, the view has zero area, or `location` lies outside the bounds.
    public static func hitTest(
        location: CGPoint,
        size: CGSize,
        candles: [ChartCandle],
        viewport: ChartViewport,
        priceRange: (min: Double, max: Double)
    ) -> ChartCrosshairPoint? {
        guard !candles.isEmpty,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              location.x.isFinite, location.y.isFinite,
              priceRange.min.isFinite, priceRange.max.isFinite,
              priceRange.max > priceRange.min,
              location.x >= 0, location.x <= size.width,
              location.y >= 0, location.y <= size.height else {
            return nil
        }
        let (lo, hi) = viewport.visibleRange(candleCount: candles.count)
        let span = hi - lo
        guard lo.isFinite, hi.isFinite, span.isFinite, span > 0 else { return nil }

        let xFrac = Double(location.x / size.width)
        let rawIndex = lo + xFrac * span - 0.5
        let index = min(max(Int(rawIndex.rounded()), 0), candles.count - 1)
        let snappedX = (Double(index) + 0.5 - lo) / span
        let yFrac = min(max(1.0 - Double(location.y / size.height), 0.0), 1.0)
        let price = priceRange.min + yFrac * (priceRange.max - priceRange.min)

        return ChartCrosshairPoint(
            candleIndex: index,
            candle: candles[index],
            price: price,
            snappedXFraction: snappedX,
            yFraction: yFrac
        )
    }

    /// Compact volume formatting (e.g. `1.24M`, `45.20K`, `823.4`, `0.0420`).
    public static func formatVolume(_ volume: Double) -> String {
        guard volume.isFinite, volume >= 0 else { return "—" }
        switch volume {
        case 1_000_000_000...: return String(format: "%.2fB", volume / 1_000_000_000)
        case 1_000_000...:     return String(format: "%.2fM", volume / 1_000_000)
        case 1_000...:         return String(format: "%.2fK", volume / 1_000)
        case 10...:            return String(format: "%.1f", volume)
        case 1...:             return String(format: "%.2f", volume)
        case let v where v > 0: return String(format: "%.4f", v)
        default:               return "0"
        }
    }

    /// Formats a price using precision derived from the visible price span.
    public static func formatPrice(_ price: Double, span: Double) -> String {
        formatPrice(price, digits: axisDigits(span: span))
    }

    /// Formats a price with a market's own decimals.
    static func formatPrice(_ price: Double, digits: Int) -> String {
        price.isFinite ? price.formatted(.number.precision(.fractionLength(digits))) : "—"
    }

    /// Decimals that show a price within `span`.
    static func axisDigits(span: Double) -> Int {
        let step = span > 0 ? GridTicks.niceStep(span: span, targetCount: 6) : 0.01
        return min(max(0, Int(-floor(log10(max(step, 1e-12)) + 1e-9))), 12)
    }

    /// Formats candle open-to-close delta and percentage change.
    public static func formatChange(open: Double, close: Double, span: Double) -> (delta: String, percent: String, isUp: Bool) {
        formatChange(open: open, close: close, digits: axisDigits(span: span))
    }

    static func formatChange(open: Double, close: Double, digits: Int) -> (delta: String, percent: String, isUp: Bool) {
        guard open.isFinite, close.isFinite else { return ("—", "—", true) }
        let diff = close - open
        let isUp = diff >= 0
        let sign = isUp ? "+" : ""
        let pct = open != 0 ? (diff / abs(open)) * 100 : 0
        let delta = "\(sign)\(formatPrice(diff, digits: digits))"
        let percent = String(format: "%@%.2f%%", sign, pct)
        return (delta, percent, isUp)
    }

    /// Formats a candle timestamp for the bottom axis pill.
    public static func formatTime(_ date: Date, visibleSpan: TimeInterval = 3600) -> String {
        let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let time = Calendar.current.dateComponents([.hour, .minute], from: date)
        // 24 hours in every region, as on the axis.
        return date.formatted(visibleSpan < 86_400 * 3 ? day : day.year()) + String(format: ", %02d:%02d", time.hour ?? 0, time.minute ?? 0)
    }
}

extension ChartCrosshair {
    /// A candle's time for the bottom axis pill. A daily candle has a date and no time of day.
    static func formatTime(_ date: Date, candles: [ChartCandle], near index: Int, visibleSpan: TimeInterval = 3600,
                           timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        guard candles.indices.contains(index), let interval = GridTicks.sampleInterval(of: candles, near: index),
              GridTicks.isDaily(candles[index], interval: interval) else {
            return formatTime(date, visibleSpan: visibleSpan)
        }
        var style = Date.FormatStyle.dateTime.year().month(.abbreviated).day()
        style.timeZone = .gmt
        style.locale = locale
        return date.formatted(style)
    }
}

/// Observable pointer location held outside `ChartView.body` so hover moves only redraw `CrosshairOverlay`,
/// never triggering `MetalChartRepresentable` updates or interrupting the 120 Hz Metal render loop.
@Observable
@MainActor
final class CrosshairState {
    var location: CGPoint? = nil
    /// A finger holds the crosshair, so dragging moves it and not the chart.
    @ObservationIgnored var isHeld = false
}

/// Draws dashed crosshair hairlines, price/time axis pills, and the top-left OHLCV readout bar.
struct CrosshairOverlay: View {
    let candles: [ChartCandle]
    var candleBuffer: ChartCandleBuffer? = nil
    let lineValues: [Double]?
    let series: ChartSeries
    let viewport: ChartViewport
    /// The chart without the labels beside it.
    let size: CGSize
    /// Space for the labels beside the chart.
    var gutter: CGSize = .zero
    let style: ChartStyle
    let effects: ChartEffects
    let liveState: ChartLiveState
    let crosshairState: CrosshairState
    let title: String?
    let onCrosshairChange: ((ChartCrosshairPoint?) -> Void)?

    private func readCandles<R>(_ body: ([ChartCandle]) -> R) -> R {
        if let candleBuffer { return candleBuffer.withCandles(body) }
        return body(candles)
    }

    private var priceRange: (min: Double, max: Double)? {
        if let manual = viewport.manualPriceRange,
           ChartViewport.isValidPriceRange(min: manual.lowerBound, max: manual.upperBound) {
            return (manual.lowerBound, manual.upperBound)
        }
        if let lo = liveState.snapshot.axisMin, let hi = liveState.snapshot.axisMax, hi > lo {
            return (lo, hi)
        }
        return readCandles { c in
            let count = max(c.count, lineValues?.count ?? 0)
            let (lo, hi) = viewport.visibleRange(candleCount: count)
            let line: [Double]? = series.contains(.line) ? (lineValues ?? c.map(\.close)) : nil
            return ChartViewport.valueRange(candles: series.contains(.candles) ? c : [], line: line, lo: lo, hi: hi)
        }
    }

    private var point: ChartCrosshairPoint? {
        guard let loc = crosshairState.location, let range = priceRange else { return nil }
        return readCandles { c in
            ChartCrosshair.hitTest(location: loc, size: size, candles: c, viewport: viewport, priceRange: range)
        }
    }

    private var visibleTimeSpan: TimeInterval {
        readCandles { c in
            guard c.count >= 2 else { return 3600 }
            let (lo, hi) = viewport.visibleRange(candleCount: c.count)
            let i0 = min(max(Int(lo.rounded(.down)), 0), c.count - 1)
            let i1 = min(max(Int(hi.rounded(.up)), 0), c.count - 1)
            return abs(c[i1].time.timeIntervalSince(c[i0].time))
        }
    }

    private func time(of point: ChartCrosshairPoint) -> String {
        let span = visibleTimeSpan
        return readCandles { ChartCrosshair.formatTime(point.candle.time, candles: $0, near: point.candleIndex, visibleSpan: span) }
    }

    private var latestCandle: ChartCandle? {
        if let candleBuffer { return candleBuffer.last }
        return candles.last
    }

    var body: some View {
        let active = point
        let range = priceRange
        let span = range.map { $0.max - $0.min } ?? 1
        let digits = GridTicks.priceDigits(style: style, candle: latestCandle, axisDigits: ChartCrosshair.axisDigits(span: span))
        let lineOpacity = Double(effects.float("crosshair", "opacity"))

        ZStack(alignment: .topLeading) {
            if let active {
                // Crisp dashed vertical + horizontal hairlines
                Canvas { context, _ in
                    let canvasSize = size
                    let x = (active.snappedXFraction * canvasSize.width).rounded() + 0.5
                    let y = ((1 - active.yFraction) * canvasSize.height).rounded() + 0.5
                    var path = Path()
                    if x >= 0 && x <= canvasSize.width {
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: canvasSize.height))
                    }
                    if y >= 0 && y <= canvasSize.height {
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: canvasSize.width, y: y))
                    }
                    context.stroke(
                        path,
                        with: .color(.white.opacity(lineOpacity)),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                    )
                }

                // Right price axis pill
                if style.showsPriceLabels {
                    let pillY = min(max(size.height * (1 - active.yFraction), 12), max(12, size.height - 12))
                    Text(ChartCrosshair.formatPrice(active.price, digits: digits))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Self.pillBackground, in: RoundedRectangle(cornerRadius: 3))
                        .fixedSize()
                        .frame(width: 90, alignment: .trailing)
                        .position(x: size.width + gutter.width - 51, y: pillY)
                }

                // Bottom time axis pill
                if style.showsTimeLabels {
                    let rawX = active.snappedXFraction * size.width
                    let pillX = min(max(rawX, 54), max(54, size.width - 54))
                    Text(time(of: active))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .fixedSize()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Self.pillBackground, in: RoundedRectangle(cornerRadius: 3))
                        .position(x: pillX, y: gutter.height > 0 ? size.height + gutter.height / 2 : size.height - 12)
                }
            }

            // Top-left OHLCV + Volume readout bar (hovered candle, or latest candle when idle)
            if effects.bool("crosshair", "readout"), let display = active?.candle ?? latestCandle {
                OHLCVReadoutBar(title: title, candle: display, digits: digits, up: style.up, down: style.down)
                    .padding(.top, 8)
                    .padding(.leading, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .onChange(of: active) { _, newValue in
            onCrosshairChange?(newValue)
        }
        .onDisappear {
            crosshairState.location = nil
            onCrosshairChange?(nil)
        }
    }

    private static let pillBackground = Color(.sRGB, red: 0.20, green: 0.24, blue: 0.30, opacity: 0.96)
}

/// Compact TradingView-style OHLCV readout shown in the top-left of the chart.
private struct OHLCVReadoutBar: View {
    let title: String?
    let candle: ChartCandle
    let digits: Int
    let up: SIMD4<Float>
    let down: SIMD4<Float>

    var body: some View {
        let ch = ChartCrosshair.formatChange(open: candle.open, close: candle.close, digits: digits)
        let c = ch.isUp ? up : down
        let accent = Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: 1)

        HStack(spacing: 8) {
            if let title, !title.isEmpty {
                Text(title)
                    .fontWeight(.semibold)
                    .foregroundStyle(.white.opacity(0.92))
            }
            item("O", ChartCrosshair.formatPrice(candle.open, digits: digits), accent)
            item("H", ChartCrosshair.formatPrice(candle.high, digits: digits), accent)
            item("L", ChartCrosshair.formatPrice(candle.low, digits: digits), accent)
            item("C", ChartCrosshair.formatPrice(candle.close, digits: digits), accent)
            Text("\(ch.delta) (\(ch.percent))")
                .foregroundStyle(accent)
            item("Vol", ChartCrosshair.formatVolume(candle.volume), .white.opacity(0.82))
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .allowsTightening(true)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
    }

    private func item(_ label: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            Text(value).foregroundStyle(color)
        }
    }
}
