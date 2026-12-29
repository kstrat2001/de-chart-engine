import Foundation
import simd

/// How far the drawn book has moved from what was on screen to the newest snapshot.
enum DepthEasing {
    /// 0 when a book arrives, exactly 1 once `duration` seconds have passed. It is a function of elapsed time,
    /// not of frames, so 60 and 120 Hz draw the same curve.
    ///
    /// Under a steady stream each snapshot restarts it from the drawn state; the shape is the engine's usual
    /// exponential, so a level that is gone still loses 95% of its drawn size within `duration`, however often books arrive.
    static func progress(elapsed: Double, duration: Double) -> Double {
        guard duration > 1e-4, elapsed < duration else { return 1 }
        guard elapsed > 0 else { return 0 }
        return LiveCandleEasing.alpha(dt: elapsed, smoothing: duration) / LiveCandleEasing.alpha(dt: duration, smoothing: duration)
    }
}

/// One side of the drawn book on its way between two snapshots.
///
/// A cumulative curve is a sum over price levels, so blending two curves price by price is the same as blending
/// the size of every level: one that appears grows from zero, one that vanishes shrinks to zero, and each stays
/// at its own price. The levels of both books are merged once per snapshot; a frame only changes the blend factor.
struct DepthBlend: Sendable {
    let isBid: Bool
    private(set) var prices: [Double] = []
    private(set) var cumulativeFrom: [Double] = []
    private(set) var cumulativeTo: [Double] = []

    init(isBid: Bool) { self.isBid = isBid }

    init(settledOn side: DepthSide) {
        isBid = side.isBid
        prices = side.prices
        cumulativeFrom = side.cumulative
        cumulativeTo = side.cumulative
    }

    /// Starts moving from what is drawn at `progress` toward `target`.
    mutating func retarget(to target: DepthSide, progress: Double) {
        let old = self
        let n = old.prices.count, m = target.prices.count
        // All residues dropped together stay under 1/10,000 of the curve's height, far less than a pixel.
        let height = max(target.total, old.drawnTotal(progress: progress))
        let negligible = height * 1e-4 / Double(max(n, 1))
        var prices: [Double] = [], from: [Double] = [], to: [Double] = []
        prices.reserveCapacity(n + m)
        from.reserveCapacity(n + m)
        to.reserveCapacity(n + m)
        var sumFrom = 0.0, sumTo = 0.0
        var i = 0, j = 0
        var before = 0.0
        while i < n || j < m {
            let takeOld = i < n && (j >= m || !DepthSide.isCloser(target.prices[j], old.prices[i], isBid: isBid))
            let takeNew = j < m && (i >= n || !DepthSide.isCloser(old.prices[i], target.prices[j], isBid: isBid))
            let price = takeOld ? old.prices[i] : target.prices[j]
            var size = 0.0
            if takeOld {
                let drawn = old.drawn(i, progress: progress)
                size = max(0, drawn - before)
                before = drawn
                i += 1
            }
            if takeNew {
                sumTo += target.sizes[j]
                j += 1
            } else if size <= negligible {
                continue
            }
            sumFrom += size
            prices.append(price)
            from.append(sumFrom)
            to.append(sumTo)
        }
        self.prices = prices
        cumulativeFrom = from
        cumulativeTo = to
    }

    private func drawn(_ i: Int, progress: Double) -> Double {
        cumulativeFrom[i] + (cumulativeTo[i] - cumulativeFrom[i]) * progress
    }

    func drawnTotal(progress: Double) -> Double { prices.isEmpty ? 0 : drawn(prices.count - 1, progress: progress) }

    /// The drawn cumulative size at `price`.
    func drawnCumulative(at price: Double, progress: Double) -> Double {
        let n = DepthSide.count(in: prices, to: price, isBid: isBid)
        return n > 0 ? drawn(n - 1, progress: progress) : 0
    }

    /// Levels for the GPU: price relative to `base`, cumulative size before and after the move.
    /// Levels closer together than `bucket` (a price distance of a pixel or two) become one step at the price
    /// nearest the middle, so thousands of levels cost no more than the chart has pixels.
    /// `lastApart` keeps the outermost level out of its neighbors' step.
    func gpuLevels(base: Double, bucket: Double, lastApart: Bool = false, into result: inout [SIMD4<Float>]) {
        result.removeAll(keepingCapacity: true)
        var current: Double?
        for i in prices.indices {
            let level = SIMD4(Float(min(max(prices[i] - base, -1e18), 1e18)), Float(cumulativeFrom[i]), Float(cumulativeTo[i]), 0)
            let slot = bucket > 0 ? (prices[i] / bucket).rounded(.down) : nil
            if let slot, slot == current, !(lastApart && i == prices.count - 1) {
                result[result.count - 1].y = level.y
                result[result.count - 1].z = level.z
            } else {
                result.append(level)
            }
            current = slot
        }
    }

    /// The largest power of two that is at most `pixels` pixels wide, so zooming regroups levels only now and then.
    static func bucket(pricePerPixel: Double, pixels: Double) -> Double {
        let width = pricePerPixel * pixels
        guard width.isFinite, width > 0 else { return 0 }
        return pow(2, floor(log2(width)))
    }
}

/// The visible window: a price range centered on the mid, and the cumulative size at the top of the plot.
struct DepthCamera: Sendable, Equatable {
    var center: Double
    var distance: Double
    var top: Double

    /// Moves a fraction `alpha` of the way to `target`, landing exactly once the rest is below a hundredth of a pixel or so.
    mutating func step(toward target: DepthCamera, alpha: Double) {
        func ease(_ value: inout Double, _ goal: Double, epsilon: Double) {
            value += (goal - value) * alpha
            if abs(goal - value) <= epsilon { value = goal }
        }
        ease(&center, target.center, epsilon: target.distance * 1e-5)
        ease(&distance, target.distance, epsilon: target.distance * 1e-5)
        ease(&top, target.top, epsilon: target.top * 1e-5)
    }
}
