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
    /// The chart without the labels beside it.
    let size: CGSize
    /// Space for the labels beside the chart.
    var gutter: CGSize = .zero
    var style = ChartStyle()
    let showsPriceLabels: Bool
    let liveState: ChartLiveState
    /// Chart background, used to fill left tags and to hide grey axis labels under pills.
    var background: SIMD4<Double> = [0.05, 0.06, 0.08, 1]
    /// Whether the live-price pill is drawn on top of this overlay.
    var showsLivePriceLabel: Bool = true

    @State private var revision = 0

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

    // Label metrics (points), matching the previous SwiftUI badges.
    private nonisolated static let labelFont = Font.system(size: 10, weight: .semibold, design: .monospaced)
    private nonisolated static let tagPadH: CGFloat = 6
    private nonisolated static let tagPadV: CGFloat = 2
    private nonisolated static let tagLeading: CGFloat = 8
    private nonisolated static let pillPadH: CGFloat = 5
    private nonisolated static let pillPadV: CGFloat = 1.5
    private nonisolated static let pillTrailing: CGFloat = 6
    private nonisolated static let corner: CGFloat = 3
    private nonisolated static let borderWidth: CGFloat = 1
    private nonisolated static let stackGap: CGFloat = 3
    private nonisolated static let elbowReach: CGFloat = 9
    private nonisolated static let connectorReach: CGFloat = 8
    private nonisolated static let connectorWidth: CGFloat = 1

    private struct TagBox {
        let item: ChartPriceLineLayout.PositionedLine
        /// Index in positioned. Layout is keyed by this, not by the line's id, so repeated ids stay distinct.
        let positionedIndex: Int
        let text: String
        let textSize: CGSize
        var width: CGFloat { textSize.width + 2 * PriceLinesOverlay.tagPadH }
        var height: CGFloat { textSize.height + 2 * PriceLinesOverlay.tagPadV }
        var anchorY: CGFloat
    }

    private struct PillBox {
        let item: ChartPriceLineLayout.PositionedLine
        let text: String
        let textSize: CGSize
        var width: CGFloat { textSize.width + 2 * PriceLinesOverlay.pillPadH }
        var height: CGFloat { textSize.height + 2 * PriceLinesOverlay.pillPadV }
        var anchorY: CGFloat
    }

    private func color(_ c: SIMD4<Float>, opacity: Double? = nil) -> Color {
        Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: opacity ?? Double(c.w))
    }

    var body: some View {
        let _ = revision
        ZStack {
            LiveStateObserver(state: liveState, revision: $revision)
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
                        targetCount: GridAxes.priceTickCount(height: size.height)
                    )
                    Canvas { ctx, canvasSize in
                        draw(ctx: &ctx, canvasSize: canvasSize, positioned: positioned, range: range, priceAxis: priceAxis)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func priceText(_ price: Double, priceAxis: GridTicks.PriceAxis) -> String {
        let digits = GridTicks.priceDigits(style: style, candle: candleBuffer?.last ?? candles.last, axisDigits: priceAxis.fractionDigits)
        return ChartCrosshair.formatPrice(price, digits: digits)
    }

    private func draw(
        ctx: inout GraphicsContext,
        canvasSize: CGSize,
        positioned: [ChartPriceLineLayout.PositionedLine],
        range: (min: Double, max: Double),
        priceAxis: GridTicks.PriceAxis
    ) {
        let bg = Color(.sRGB, red: background.x, green: background.y, blue: background.z, opacity: 1)
        func resolvedText(_ s: String) -> (GraphicsContext.ResolvedText, CGSize) {
            let t = ctx.resolve(Text(s).font(Self.labelFont).foregroundStyle(.white))
            return (t, t.measure(in: CGSize(width: 2000, height: 200)))
        }
        func clampY(_ y: CGFloat, half: CGFloat) -> CGFloat {
            min(max(y, half), max(half, size.height - half))
        }

        // Left tags
        var tags: [TagBox] = []
        for (index, item) in positioned.enumerated() {
            guard let tag = item.line.tag, !tag.isEmpty else { continue }
            let (_, ts) = resolvedText(tag)
            var box = TagBox(item: item, positionedIndex: index, text: tag, textSize: ts, anchorY: 0)
            box.anchorY = clampY(item.y, half: box.height / 2)
            tags.append(box)
        }
        let tagPlaced = PriceLineLabelLayout.stack(
            tags.enumerated().map { i, t in .init(id: String(i), anchorY: t.anchorY, height: t.height, price: t.item.line.price) },
            gap: Self.stackGap,
            bounds: min(max(style.tagTopInset, 0), size.height / 2)...size.height
        )
        // Keyed by the tag's index in tags.
        var tagCenter: [Int: CGFloat] = [:]
        for placed in tagPlaced {
            if let i = Int(placed.id) { tagCenter[i] = placed.centerY }
        }
        func tagY(_ i: Int) -> CGFloat { tagCenter[i] ?? tags[i].anchorY }

        // Where each line starts on the left: after its tag, or after the elbow of a moved tag.
        // Keyed by index in positioned.
        var lineStart: [Int: CGFloat] = [:]
        struct Elbow { let tagIndex: Int; let fromY: CGFloat; let toY: CGFloat; let chipRight: CGFloat; let color: Color }
        var elbows: [Elbow] = []
        // Group moved tags into clusters of vertically adjacent moved tags so their elbows share one vertical.
        let movedTags = tags.indices.filter { i in abs(tagY(i) - tags[i].anchorY) > 0.5 }
            .sorted { tagY($0) < tagY($1) }
        var clusterOf: [Int: Int] = [:]
        var clusterRight: [Int: CGFloat] = [:]
        var cluster = -1
        var prevBottom: CGFloat = -.infinity
        for i in movedTags {
            let t = tags[i]
            let c = tagY(i)
            if c - t.height / 2 > prevBottom + Self.stackGap + 1 { cluster += 1 }
            clusterOf[i] = cluster
            clusterRight[cluster] = max(clusterRight[cluster] ?? 0, Self.tagLeading + t.width)
            prevBottom = max(prevBottom, c + t.height / 2)
        }
        for (i, t) in tags.enumerated() {
            let right = Self.tagLeading + t.width
            if let k = clusterOf[i], let cr = clusterRight[k] {
                let elbowX = cr + Self.elbowReach
                lineStart[t.positionedIndex] = elbowX
                elbows.append(Elbow(tagIndex: i, fromY: tagY(i), toY: t.item.y.rounded() + 0.5,
                                    chipRight: right, color: color(t.item.line.color)))
            } else {
                lineStart[t.positionedIndex] = right
            }
        }

        // Right-axis pills
        var pills: [PillBox] = []
        if showsPriceLabels {
            for item in positioned where item.line.showsPricePill {
                let text = item.line.priceLabel ?? priceText(item.line.price, priceAxis: priceAxis)
                guard !text.isEmpty else { continue }
                let (_, ts) = resolvedText(text)
                var box = PillBox(item: item, text: text, textSize: ts, anchorY: 0)
                box.anchorY = clampY(item.y, half: box.height / 2)
                pills.append(box)
            }
        }
        // Live-price pill (drawn above this overlay by LastPriceLabel): same caption font, vertical padding 1.
        var liveObstacle: PriceLineLabelLayout.Obstacle?
        var liveSpan: (top: CGFloat, bottom: CGFloat, left: CGFloat)?
        let snap = liveState.snapshot
        if showsLivePriceLabel, snap.isVisible {
            let liveText = ctx.resolve(Text(liveState.text).font(.caption.monospacedDigit().weight(.semibold)))
            let ls = liveText.measure(in: CGSize(width: 2000, height: 200))
            let h = ls.height + 2
            let y = size.height * (1 - snap.yFraction)
            if y.isFinite {
                liveObstacle = PriceLineLabelLayout.Obstacle(centerY: y, height: h)
                let w = max(ls.width + 10, 0)
                liveSpan = (y - h / 2, y + h / 2, canvasSize.width - Self.pillTrailing - w)
            }
        }
        let pillPlaced = PriceLineLabelLayout.placeAvoiding(
            pills.enumerated().map { i, p in .init(id: String(i), anchorY: p.anchorY, height: p.height, price: p.item.line.price) },
            obstacles: liveObstacle.map { [$0] } ?? [],
            gap: Self.stackGap,
            bounds: 0...size.height
        )
        // placeAvoiding returns one placement per input, in input order, so zip by position.
        var pillCenter: [Int: CGFloat] = [:]
        for (i, placed) in pillPlaced.enumerated() where i < pills.count {
            pillCenter[i] = placed.centerY
        }
        func pillY(_ i: Int) -> CGFloat { pillCenter[i] ?? pills[i].anchorY }

        var pillSpans: [(top: CGFloat, bottom: CGFloat)] = []
        if let liveSpan { pillSpans.append((liveSpan.top, liveSpan.bottom)) }
        for (i, p) in pills.enumerated() {
            let c = pillY(i)
            pillSpans.append((c - p.height / 2, c + p.height / 2))
        }

        // 0. Hide grey grid labels that collide with a pill.
        if showsPriceLabels, !pillSpans.isEmpty {
            let grey = ctx.resolve(Text("0").font(.caption.monospacedDigit()))
            let gh = grey.measure(in: CGSize(width: 200, height: 200)).height
            for tick in priceAxis.ticks {
                guard let frac = ChartPriceLineLayout.yFraction(for: tick.value, min: range.min, max: range.max) else { continue }
                let y = size.height * (1 - frac)
                guard y > 8 && y < size.height - 8 else { continue }
                let cy = y - 1
                let top = cy - gh / 2, bottom = cy + gh / 2
                if pillSpans.contains(where: { bottom > $0.top - 1 && top < $0.bottom + 1 }) {
                    // Cover the grey label with the chart background before lines and pills are drawn.
                    let cover = CGRect(x: gutter.width > 0 ? size.width : size.width - 100, y: top - 1, width: max(gutter.width, 100), height: gh + 2)
                    ctx.fill(Path(cover), with: .color(bg))
                }
            }
        }

        // 1. Price lines, starting after tags/elbows.
        for (index, item) in positioned.enumerated() {
            let y = item.y.rounded() + 0.5
            let startX = lineStart[index] ?? 0
            var path = Path()
            path.move(to: CGPoint(x: startX, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
            ctx.stroke(path, with: .color(color(item.line.color)),
                       style: StrokeStyle(lineWidth: max(0.5, item.line.lineWidth), dash: item.line.dashPattern))
        }

        // 2. Elbows from moved left tags back to their price lines.
        for e in elbows {
            guard let k = clusterOf[e.tagIndex], let cr = clusterRight[k] else { continue }
            let elbowX = cr + Self.elbowReach
            var p = Path()
            p.move(to: CGPoint(x: e.chipRight, y: e.fromY))
            p.addLine(to: CGPoint(x: elbowX, y: e.fromY))
            p.addLine(to: CGPoint(x: elbowX, y: e.toY))
            ctx.stroke(p, with: .color(e.color), style: StrokeStyle(lineWidth: Self.connectorWidth, lineJoin: .miter))
        }

        // 3. Left tags: dark chips with a colored outline.
        for (i, t) in tags.enumerated() {
            let c = tagY(i)
            let rect = CGRect(x: Self.tagLeading, y: c - t.height / 2, width: t.width, height: t.height)
            let shape = Path(roundedRect: rect.insetBy(dx: Self.borderWidth / 2, dy: Self.borderWidth / 2), cornerRadius: Self.corner)
            ctx.fill(Path(roundedRect: rect, cornerRadius: Self.corner), with: .color(bg))
            ctx.stroke(shape, with: .color(color(t.item.line.color)), lineWidth: Self.borderWidth)
            let (rt, _) = resolvedText(t.text)
            ctx.draw(rt, at: CGPoint(x: rect.minX + Self.tagPadH, y: c), anchor: .leading)
        }

        // 4. Right-axis pills and connectors for moved pills.
        for (i, p) in pills.enumerated() {
            let c = pillY(i)
            let rect = CGRect(x: canvasSize.width - Self.pillTrailing - p.width, y: c - p.height / 2, width: p.width, height: p.height)
            if abs(c - p.anchorY) > 0.5 {
                let lineY = p.item.y.rounded() + 0.5
                let cx = rect.minX - Self.connectorReach
                var path = Path()
                path.move(to: CGPoint(x: rect.minX, y: c))
                path.addLine(to: CGPoint(x: cx, y: c))
                path.addLine(to: CGPoint(x: cx, y: lineY))
                path.addLine(to: CGPoint(x: rect.minX, y: lineY))
                ctx.stroke(path, with: .color(color(p.item.line.color)), style: StrokeStyle(lineWidth: Self.connectorWidth))
            }
            ctx.fill(Path(roundedRect: rect, cornerRadius: Self.corner), with: .color(color(p.item.line.color, opacity: 0.92)))
            let (rt, _) = resolvedText(p.text)
            ctx.draw(rt, at: CGPoint(x: rect.midX, y: c), anchor: .center)
        }
    }
}
