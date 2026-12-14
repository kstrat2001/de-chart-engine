import Foundation

/// Which slice of the data is visible. X is measured in candle (sample) indices.
/// Candles and the line series share one viewport.
public struct ChartViewport: Sendable, Equatable {
    public static let minVisible = 10.0
    public static let maxVisible = 3000.0
    /// Empty slots kept to the right of the newest sample while following.
    public static let rightPadding = 8.0

    /// Number of samples across the width of the view.
    public var visibleCount: Double
    /// Index at the right edge. `nil` means follow the newest sample.
    public var rightEdge: Double?

    public init(visibleCount: Double = 120, rightEdge: Double? = nil) {
        self.visibleCount = min(max(visibleCount, Self.minVisible), Self.maxVisible)
        self.rightEdge = rightEdge
    }

    public var isFollowingLatest: Bool { rightEdge == nil }

    /// The visible index range `lo..<hi` for a series of `candleCount` samples.
    public func visibleRange(candleCount: Int) -> (lo: Double, hi: Double) {
        let right = rightEdge ?? (Double(candleCount) + Self.rightPadding)
        return (right - visibleCount, right)
    }

    /// Pans by `delta` samples. Positive moves back in time (content follows a drag to the right).
    public mutating func pan(byCandles delta: Double, candleCount: Int) {
        let latest = Double(candleCount) + Self.rightPadding
        var right = (rightEdge ?? latest) - delta
        right = max(right, min(visibleCount * 0.25, latest))
        rightEdge = right >= latest ? nil : right
    }

    /// Zooms around the right edge. A factor above 1 zooms in (fewer samples).
    public mutating func zoom(by factor: Double) {
        guard factor > 0, factor.isFinite else { return }
        visibleCount = min(max(visibleCount / factor, Self.minVisible), Self.maxVisible)
    }

    /// Low and high price of the visible candles, padded by `padding` of the span on each side.
    public static func priceRange(of candles: [ChartCandle], lo: Double, hi: Double, padding: Double = 0.06) -> (min: Double, max: Double)? {
        valueRange(candles: candles, line: nil, lo: lo, hi: hi, padding: padding)
    }

    /// Low and high value across the visible candles and line values, padded by `padding` of the span on each side.
    public static func valueRange(candles: [ChartCandle], line: [Double]?, lo: Double, hi: Double, padding: Double = 0.06) -> (min: Double, max: Double)? {
        let first = max(0, Int(lo.rounded(.down)))
        let lastIndex = Int(hi.rounded(.up))
        var low = Double.infinity
        var high = -Double.infinity
        if first < min(candles.count, lastIndex) {
            for c in candles[first..<min(candles.count, lastIndex)] {
                low = min(low, c.low)
                high = max(high, c.high)
            }
        }
        if let line, first < min(line.count, lastIndex) {
            for v in line[first..<min(line.count, lastIndex)] where v.isFinite {
                low = min(low, v)
                high = max(high, v)
            }
        }
        return padded(low: low, high: high, padding: padding)
    }

    /// Pads a low/high pair by padding of the span on each side; nil unless both are finite.
    public static func padded(low: Double, high: Double, padding: Double = 0.06) -> (min: Double, max: Double)? {
        guard low.isFinite, high.isFinite else { return nil }
        var span = high - low
        if span <= 0 { span = max(abs(high) * 0.001, 1e-9) }
        return (low - span * padding, high + span * padding)
    }
}
