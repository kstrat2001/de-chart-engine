import CoreGraphics

/// Pure placement for price-line labels: left tags stack apart when they would overlap, and right-axis pills
/// move to the nearest free slot when they would collide with the live-price pill or each other.
public enum PriceLineLabelLayout {
    /// A label to place. `anchorY` is the y of its price line (top-origin view coordinates).
    public struct Item: Equatable, Sendable {
        public var id: String
        public var anchorY: CGFloat
        public var height: CGFloat
        /// Tie-breaker for equal anchors: higher price sorts first (above).
        public var price: Double

        public init(id: String, anchorY: CGFloat, height: CGFloat, price: Double = 0) {
            self.id = id
            self.anchorY = anchorY
            self.height = height
            self.price = price
        }
    }

    /// A placed label. `centerY` differs from `anchorY` when the label was moved off its price.
    public struct Placed: Equatable, Sendable {
        public var id: String
        public var anchorY: CGFloat
        public var centerY: CGFloat

        public var isMoved: Bool { abs(centerY - anchorY) > 0.5 }
    }

    /// A vertical span that labels must avoid (for example the live-price pill).
    public struct Obstacle: Equatable, Sendable {
        public var top: CGFloat
        public var bottom: CGFloat

        public init(centerY: CGFloat, height: CGFloat) {
            top = centerY - height / 2
            bottom = centerY + height / 2
        }
    }

    private static func sorted(_ items: [Item]) -> [Item] {
        items.sorted {
            if $0.anchorY != $1.anchorY { return $0.anchorY < $1.anchorY }
            if $0.price != $1.price { return $0.price > $1.price }
            return $0.id < $1.id
        }
    }

    /// Stacks labels in price order (top to bottom). A label keeps its price unless it would come within `gap`
    /// of the label above it; then it is pushed down. A stack that runs past the bottom is shifted up, and one
    /// that runs past the top is pushed back down.
    public static func stack(_ items: [Item], gap: CGFloat, bounds: ClosedRange<CGFloat>) -> [Placed] {
        let items = sorted(items)
        guard !items.isEmpty else { return [] }
        var centers = items.map(\.anchorY)
        for i in 1..<items.count {
            let minCenter = centers[i - 1] + (items[i - 1].height + items[i].height) / 2 + gap
            centers[i] = max(centers[i], minCenter)
        }
        let n = items.count
        let overflowBottom = centers[n - 1] + items[n - 1].height / 2 - bounds.upperBound
        if overflowBottom > 0 {
            for i in 0..<n { centers[i] -= overflowBottom }
            for i in stride(from: n - 2, through: 0, by: -1) {
                let maxCenter = centers[i + 1] - (items[i + 1].height + items[i].height) / 2 - gap
                centers[i] = min(centers[i], maxCenter)
            }
        }
        let overflowTop = bounds.lowerBound - (centers[0] - items[0].height / 2)
        if overflowTop > 0 {
            for i in 0..<n { centers[i] += overflowTop }
            for i in 1..<n {
                let minCenter = centers[i - 1] + (items[i - 1].height + items[i].height) / 2 + gap
                centers[i] = max(centers[i], minCenter)
            }
        }
        return items.indices.map { Placed(id: items[$0].id, anchorY: items[$0].anchorY, centerY: centers[$0]) }
    }

    /// Places pills at their price unless that collides with an obstacle or an already placed pill; a colliding
    /// pill moves to the nearest free center above or below (ties go above). Obstacles never move.
    public static func placeAvoiding(
        _ items: [Item],
        obstacles: [Obstacle],
        gap: CGFloat,
        bounds: ClosedRange<CGFloat>
    ) -> [Placed] {
        // Place pills nearest an obstacle first so the ones closest to the live price get the closest slots.
        // Order by input index so repeated ids stay separate items.
        let order = items.indices.sorted { ia, ib in
            let a = items[ia], b = items[ib]
            let da = obstacles.map { abs(($0.top + $0.bottom) / 2 - a.anchorY) }.min() ?? 0
            let db = obstacles.map { abs(($0.top + $0.bottom) / 2 - b.anchorY) }.min() ?? 0
            if da != db { return da < db }
            if a.anchorY != b.anchorY { return a.anchorY < b.anchorY }
            if a.id != b.id { return a.id < b.id }
            return ia < ib
        }
        var taken = obstacles
        var result = [Placed?](repeating: nil, count: items.count)
        for index in order {
            let item = items[index]
            let half = item.height / 2
            func fits(_ c: CGFloat) -> Bool {
                guard c - half >= bounds.lowerBound, c + half <= bounds.upperBound else { return false }
                let top = c - half - gap, bottom = c + half + gap
                return !taken.contains { bottom > $0.top && top < $0.bottom }
            }
            var center = item.anchorY
            if !fits(center) {
                // Candidate centers sit just outside each taken span.
                var candidates: [CGFloat] = []
                for t in taken {
                    candidates.append(t.top - gap - half)
                    candidates.append(t.bottom + gap + half)
                }
                candidates.append(min(max(center, bounds.lowerBound + half), bounds.upperBound - half))
                let free = candidates.filter(fits)
                if let best = free.min(by: { a, b in
                    let da = abs(a - item.anchorY), db = abs(b - item.anchorY)
                    if abs(da - db) > 0.01 { return da < db }
                    return a < b
                }) {
                    center = best
                } else {
                    center = min(max(center, bounds.lowerBound + half), bounds.upperBound - half)
                }
            }
            taken.append(Obstacle(centerY: center, height: item.height))
            result[index] = Placed(id: item.id, anchorY: item.anchorY, centerY: center)
        }
        return result.compactMap { $0 }
    }
}
