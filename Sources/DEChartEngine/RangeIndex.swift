/// Min/max segment tree over a sample series, for the price auto-fit of the visible window.
/// Updates touch only the changed tail (appends, the live candle); queries are O(log n).
/// Non-finite values are ignored, matching ChartViewport.valueRange.
struct RangeIndex {
    private var size = 0          // leaves (power of two)
    private(set) var count = 0
    private var lows: [Double] = []
    private var highs: [Double] = []

    /// Sets the series to count samples, refreshing samples from start on.
    mutating func update(count newCount: Int, from start: Int, low: (Int) -> Double, high: (Int) -> Double) {
        var from = max(0, min(start, newCount))
        if newCount > size {
            var s = max(size, 256)
            while s < newCount { s *= 2 }
            size = s
            lows = Array(repeating: .infinity, count: 2 * s)
            highs = Array(repeating: -.infinity, count: 2 * s)
            from = 0
        }
        let oldCount = count
        count = newCount
        let end = max(newCount, oldCount)
        guard from < end else { return }
        for i in from..<end {
            if i < newCount {
                let l = low(i), h = high(i)
                lows[size + i] = l.isFinite ? l : .infinity
                highs[size + i] = h.isFinite ? h : -.infinity
            } else {
                lows[size + i] = .infinity
                highs[size + i] = -.infinity
            }
        }
        var lo = (size + from) / 2
        var hi = (size + end - 1) / 2
        while lo >= 1 {
            for n in lo...hi {
                lows[n] = Swift.min(lows[2 * n], lows[2 * n + 1])
                highs[n] = Swift.max(highs[2 * n], highs[2 * n + 1])
            }
            if lo == 1 { break }
            lo /= 2
            hi /= 2
        }
    }

    /// Min and max over lower..<upper, or nil when that range has no finite values.
    func query(_ lower: Int, _ upper: Int) -> (min: Double, max: Double)? {
        var l = max(0, lower) + size
        var r = min(upper, count) + size
        guard l < r else { return nil }
        var low = Double.infinity, high = -Double.infinity
        while l < r {
            if l & 1 == 1 { low = Swift.min(low, lows[l]); high = Swift.max(high, highs[l]); l += 1 }
            if r & 1 == 1 { r -= 1; low = Swift.min(low, lows[r]); high = Swift.max(high, highs[r]) }
            l /= 2
            r /= 2
        }
        return low.isFinite && high.isFinite ? (low, high) : nil
    }
}
