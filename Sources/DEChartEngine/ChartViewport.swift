import Foundation

/// Which slice of the candle array is visible. X is measured in candle indices.
public struct ChartViewport: Sendable, Equatable {
    public static let minVisible = 10.0
    public static let maxVisible = 3000.0
    /// Empty candle slots kept to the right of the newest candle while following.
    public static let rightPadding = 8.0

    /// Number of candles across the width of the view.
    public var visibleCount: Double
    /// Index at the right edge. `nil` means follow the newest candle.
    public var rightEdge: Double?

    public init(visibleCount: Double = 120, rightEdge: Double? = nil) {
        self.visibleCount = min(max(visibleCount, Self.minVisible), Self.maxVisible)
        self.rightEdge = rightEdge
    }

    public var isFollowingLatest: Bool { rightEdge == nil }

    /// The visible index range `lo..<hi` for a series of `candleCount` candles.
    public func visibleRange(candleCount: Int) -> (lo: Double, hi: Double) {
        let right = rightEdge ?? (Double(candleCount) + Self.rightPadding)
        return (right - visibleCount, right)
    }

    /// Pans by `delta` candles. Positive moves back in time (content follows a drag to the right).
    public mutating func pan(byCandles delta: Double, candleCount: Int) {
        let latest = Double(candleCount) + Self.rightPadding
        var right = (rightEdge ?? latest) - delta
        right = max(right, min(visibleCount * 0.25, latest))
        rightEdge = right >= latest ? nil : right
    }

    /// Zooms around the right edge. A factor above 1 zooms in (fewer candles).
    public mutating func zoom(by factor: Double) {
        guard factor > 0, factor.isFinite else { return }
        visibleCount = min(max(visibleCount / factor, Self.minVisible), Self.maxVisible)
    }

    /// Low and high price of the visible candles, padded by `padding` of the span on each side.
    public static func priceRange(of candles: [ChartCandle], lo: Double, hi: Double, padding: Double = 0.06) -> (min: Double, max: Double)? {
        let first = max(0, Int(lo.rounded(.down)))
        let last = min(candles.count, Int(hi.rounded(.up)))
        guard first < last else { return nil }
        var low = Double.infinity
        var high = -Double.infinity
        for c in candles[first..<last] {
            low = min(low, c.low)
            high = max(high, c.high)
        }
        guard low.isFinite, high.isFinite else { return nil }
        var span = high - low
        if span <= 0 { span = max(abs(high) * 0.001, 1e-9) }
        return (low - span * padding, high + span * padding)
    }
}
