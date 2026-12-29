import CoreGraphics
import Foundation
import SwiftUI

extension ChartView {
    /// Draws `history` as a heatmap behind the chart while the "heatmap" effect is on (it's off by default).
    ///
    /// Append snapshots to the history from any thread; the chart picks them up on its next frame without a SwiftUI
    /// update. Columns line up with the candles by time, so the chart needs candles, not only `lineValues`.
    /// The crosshair says how much size rested under the pointer.
    public func orderBook(_ history: OrderBookHistory?) -> ChartView {
        var chart = self
        chart.orderBookHistory = history
        return chart
    }
}

/// Maps the pointer to the time and price span the heatmap shows there.
enum OrderBookProbe {
    /// Usual distance between the newest candles in milliseconds, so a gap doesn't count.
    static func usualSpacing(_ candles: [ChartCandle], interval: TimeInterval? = nil) -> Int64 {
        guard let seconds = interval ?? GridTicks.sampleInterval(of: candles, near: candles.count - 1), seconds < 1e12 else { return 60_000 }
        return max(1, Int64((seconds * 1000).rounded()))
    }

    /// The time at a position on the candle axis (candle index plus the fraction of its slot), or nil outside the candles.
    static func time(at position: Double, candles: [ChartCandle], interval: TimeInterval? = nil) -> Date? {
        guard position.isFinite, position >= 0, position < Double(candles.count) else { return nil }
        func ms(_ i: Int) -> Int64 {
            let value = candles[i].time.timeIntervalSince1970 * 1000
            return value.isFinite && abs(value) < 1e17 ? Int64(value.rounded()) : 0
        }
        let i = Int(position)
        let usual = usualSpacing(candles, interval: interval)
        var length = i + 1 < candles.count ? ms(i + 1) - ms(i) : usual
        if length <= 0 || Double(length) > Double(usual) * 1.5 { length = usual }
        return Date(timeIntervalSince1970: (Double(ms(i)) + (position - Double(i)) * Double(length)) / 1000)
    }

    /// `resting(at:)` for a chart on a buffer: up to the playhead when a playback drives it.
    static func resting(at location: CGPoint, size: CGSize, history: OrderBookHistory, buffer: ChartCandleBuffer,
                        viewport: ChartViewport, sampleCount: Int, priceRange: (min: Double, max: Double)) -> OrderBookHistory.RestingSize? {
        let motion = buffer.motion // before withCandles, which holds the buffer's lock
        return buffer.withCandles {
            resting(at: location, size: size, history: history, candles: $0, viewport: viewport, sampleCount: sampleCount,
                    priceRange: priceRange, motion: motion)
        }
    }

    /// The largest size under a one-point square at `location` (origin top left).
    static func resting(at location: CGPoint, size: CGSize, history: OrderBookHistory, candles: [ChartCandle],
                        viewport: ChartViewport, sampleCount: Int, priceRange: (min: Double, max: Double), motion: ChartBufferMotion = .init()) -> OrderBookHistory.RestingSize? {
        guard size.width > 0, size.height > 0, location.x >= 0, location.x < size.width, location.y >= 0, location.y <= size.height,
              priceRange.max > priceRange.min, let bucket = history.bucketSize else { return nil }
        let (lo, hi) = viewport.visibleRange(candleCount: sampleCount)
        let slotsPerPoint = (hi - lo) / size.width
        let position = lo + location.x * slotsPerPoint
        guard let from = time(at: position, candles: candles, interval: motion.interval) else { return nil }
        let to = time(at: min(position + slotsPerPoint, Double(candles.count) - 1e-9), candles: candles, interval: motion.interval) ?? from
        let pricePerPoint = (priceRange.max - priceRange.min) / size.height
        let price = priceRange.max - location.y * pricePerPoint
        // Zoomed in, only the bucket under the pointer counts; zoomed out, a point covers several.
        let reach = pricePerPoint > bucket ? pricePerPoint / 2 : 0
        return history.largestSize(from: from, to: max(from, to), prices: (price - reach)...(price + reach), until: motion.limitMs)
    }
}

/// A line under the OHLCV bar with the size that rested under the pointer, and the heatmap's VoiceOver summary.
/// Its own view, so pointer moves don't touch the chart.
struct OrderBookReadout: View {
    let history: OrderBookHistory
    let candles: [ChartCandle]
    let candleBuffer: ChartCandleBuffer?
    /// Changes with the playhead, so the view is updated.
    let candleVersion: UInt64
    let sampleCount: Int
    let viewport: ChartViewport
    let size: CGSize
    let effects: ChartEffects
    let showsPointer: Bool
    let liveState: ChartLiveState
    let crosshairState: CrosshairState
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var priceRange: (min: Double, max: Double)? {
        if let manual = viewport.manualPriceRange { return (manual.lowerBound, manual.upperBound) }
        guard let lo = liveState.snapshot.axisMin, let hi = liveState.snapshot.axisMax, hi > lo else { return nil }
        return (lo, hi)
    }

    private var resting: OrderBookHistory.RestingSize? {
        guard showsPointer, let location = crosshairState.location, let range = priceRange else { return nil }
        if let candleBuffer {
            return OrderBookProbe.resting(at: location, size: size, history: history, buffer: candleBuffer, viewport: viewport,
                                          sampleCount: sampleCount, priceRange: range)
        }
        return OrderBookProbe.resting(at: location, size: size, history: history, candles: candles, viewport: viewport,
                                      sampleCount: sampleCount, priceRange: range)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let resting, let range = priceRange {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color(resting.side))
                        .frame(width: 8, height: 8)
                    Text(Self.text(resting, span: range.max - range.min))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                .padding(.top, 36)
                .padding(.leading, 10)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Order book heatmap")
        .accessibilityValue(voiceOver ? Self.summary(of: history, until: candleBuffer?.motion.limitMs) : "")
    }

    private func color(_ side: OrderBookHistory.Side) -> Color {
        let c = effects.color("heatmap", side == .bid ? "bidColor" : "askColor")
        return Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: 1)
    }

    static func text(_ resting: OrderBookHistory.RestingSize, span: Double) -> String {
        "\(ChartCrosshair.formatVolume(resting.size)) \(resting.side == .bid ? "bid" : "ask") resting at \(ChartCrosshair.formatPrice(resting.price, span: span))"
    }

    /// The largest order on each side of the newest book, or of the newest one at `until`, in words.
    static func summary(of history: OrderBookHistory, until: Int64? = nil) -> String {
        let (bid, ask) = history.newestWalls(until: until)
        let parts = [bid, ask].compactMap { wall in
            wall.map { "largest \($0.side == .bid ? "bid" : "ask") \(ChartCrosshair.formatVolume($0.size)) at \(ChartCrosshair.formatPrice($0.price, span: $0.price * 0.01))" }
        }
        return parts.isEmpty ? "No orders recorded" : parts.joined(separator: ", ")
    }
}
