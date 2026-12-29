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
    /// Manual vertical price range (`lowerBound < upperBound`), or `nil` for auto-fit to visible data.
    public var manualPriceRange: ClosedRange<Double>?
    /// Shift of the right edge while following, in samples. Playback glides with it; see ChartPlayback.gliding(_:).
    var followOffset = 0.0
    /// Playback shows the latest candles because the stored view had none left. ChartView then stores that.
    var lostItsCandles = false

    public init(visibleCount: Double = 120, rightEdge: Double? = nil, manualPriceRange: ClosedRange<Double>? = nil) {
        self.visibleCount = min(max(visibleCount, Self.minVisible), Self.maxVisible)
        self.rightEdge = rightEdge
        if let r = manualPriceRange, Self.isValidPriceRange(min: r.lowerBound, max: r.upperBound) {
            self.manualPriceRange = r
        } else {
            self.manualPriceRange = nil
        }
    }

    public var isFollowingLatest: Bool { rightEdge == nil }
    /// `true` when the vertical price axis auto-fits to the visible candles/line.
    public var isAutoPriceScale: Bool { manualPriceRange == nil }

    /// Returns true if `(min, max)` is finite and has a positive non-degenerate span.
    public static func isValidPriceRange(min: Double, max: Double) -> Bool {
        guard min.isFinite, max.isFinite, max > min else { return false }
        let span = max - min
        let minSpan = Swift.max(Swift.max(abs(min), abs(max)) * 1e-12, 1e-15)
        return span.isFinite && span >= minSpan
    }

    /// Locks the vertical price axis to an explicit finite range (`min < max`). Invalid bounds are ignored.
    public mutating func setManualPriceRange(min: Double, max: Double) {
        guard Self.isValidPriceRange(min: min, max: max) else { return }
        manualPriceRange = min...max
    }

    /// Scales the vertical price axis around `anchorRange`'s midpoint by `factor`.
    /// Values > 1 widen the price span (zoom out vertically); values < 1 tighten it (zoom in vertically).
    public mutating func scalePriceAxis(by factor: Double, around anchorRange: (min: Double, max: Double)) {
        guard factor.isFinite, factor > 0, Self.isValidPriceRange(min: anchorRange.min, max: anchorRange.max) else { return }
        let mid = (anchorRange.min + anchorRange.max) * 0.5
        guard mid.isFinite else { return }
        let rawHalf = (anchorRange.max - anchorRange.min) * 0.5 * factor
        guard rawHalf.isFinite, rawHalf > 0 else { return }
        let minHalf = Swift.max(abs(mid) * 1e-7, 1e-9)
        let maxHalf = Swift.max(abs(mid) * 1e4, 1e12)
        let half = Swift.min(Swift.max(rawHalf, minHalf), maxHalf)
        let lo = mid - half
        let hi = mid + half
        guard Self.isValidPriceRange(min: lo, max: hi) else { return }
        manualPriceRange = lo...hi
    }

    /// Resets the vertical price axis back to automatic fitting.
    public mutating func resetPriceScale() {
        manualPriceRange = nil
    }

    /// The visible index range `lo..<hi` for a series of `candleCount` samples.
    public func visibleRange(candleCount: Int) -> (lo: Double, hi: Double) {
        let right = rightEdge ?? (Double(candleCount) + Self.rightPadding + followOffset)
        return (right - visibleCount, right)
    }

    /// Whether a view the user has panned to would be blank: the middle of the newest candle is left of it, or the
    /// first candle right of it.
    func isEmpty(candleCount: Int) -> Bool {
        guard rightEdge != nil, candleCount > 0 else { return false }
        let (lo, hi) = visibleRange(candleCount: candleCount)
        return !(lo <= Double(candleCount) - 0.5 && hi >= 0.5) // also when the edge is not a number
    }

    /// Pans by `delta` samples. Positive moves back in time (content follows a drag to the right).
    public mutating func pan(byCandles delta: Double, candleCount: Int) {
        let latest = Double(candleCount) + Self.rightPadding
        var right = (rightEdge ?? latest + followOffset) - delta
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
