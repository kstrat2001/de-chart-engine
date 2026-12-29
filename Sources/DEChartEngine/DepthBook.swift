import Foundation

/// One side of a book as a step function: valid levels ordered from the best price outward, with running totals.
struct DepthSide: Sendable, Equatable {
    let isBid: Bool
    private(set) var prices: [Double] = []
    private(set) var sizes: [Double] = []
    private(set) var cumulative: [Double] = []

    /// Prices and sizes beyond this are treated as corrupt; it keeps sums and GPU floats finite.
    static let limit = 1e24

    init(isBid: Bool) { self.isBid = isBid }

    /// Drops non-finite, zero and negative entries, sorts if needed and merges equal prices.
    init(isBid: Bool, levels: [OrderBookLevel]) {
        self.isBid = isBid
        var valid = levels.filter { abs($0.price) <= Self.limit && $0.size > 0 && $0.size <= Self.limit }
        let isSorted = valid.indices.dropFirst().allSatisfy { !Self.isCloser(valid[$0].price, valid[$0 - 1].price, isBid: isBid) }
        if !isSorted { valid.sort { Self.isCloser($0.price, $1.price, isBid: isBid) } }
        prices.reserveCapacity(valid.count)
        sizes.reserveCapacity(valid.count)
        cumulative.reserveCapacity(valid.count)
        var total = 0.0
        for level in valid {
            total += level.size
            if prices.last == level.price {
                sizes[sizes.count - 1] += level.size
                cumulative[cumulative.count - 1] = total
            } else {
                prices.append(level.price)
                sizes.append(level.size)
                cumulative.append(total)
            }
        }
    }

    var best: Double? { prices.first }
    var total: Double { cumulative.last ?? 0 }

    /// Whether a is nearer the middle of the book than b.
    static func isCloser(_ a: Double, _ b: Double, isBid: Bool) -> Bool { isBid ? a > b : a < b }

    /// Number of leading levels from the best price out to `price`, inclusive.
    static func count(in prices: [Double], to price: Double, isBid: Bool) -> Int {
        var lo = 0, hi = prices.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if isCloser(price, prices[mid], isBid: isBid) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    /// Size resting between the best price and `price`, inclusive.
    func cumulative(at price: Double) -> Double {
        let n = Self.count(in: prices, to: price, isBid: isBid)
        return n > 0 ? cumulative[n - 1] : 0
    }
}

/// A validated book with everything the chart and its labels derive from it. Built once per snapshot.
struct DepthBook: Sendable, Equatable {
    let bids: DepthSide
    let asks: DepthSide
    /// Halfway between the best prices, or the best price of the only side. Nil for an empty book.
    let mid: Double?
    /// Negative when the book is crossed; nil unless both sides have levels.
    let spread: Double?
    /// Decimals that show the book's prices exactly, or 8 or more when none do.
    let priceDigits: Int
    /// Spoken description for VoiceOver.
    let summary: String

    init(_ snapshot: OrderBookSnapshot) {
        bids = DepthSide(isBid: true, levels: snapshot.bids)
        asks = DepthSide(isBid: false, levels: snapshot.asks)
        switch (bids.best, asks.best) {
        case let (bid?, ask?):
            mid = bid + (ask - bid) / 2
            spread = ask - bid
        case let (bid?, nil): (mid, spread) = (bid, nil)
        case let (nil, ask?): (mid, spread) = (ask, nil)
        case (nil, nil): (mid, spread) = (nil, nil)
        }
        priceDigits = Self.digits(for: bids.prices.prefix(20) + asks.prices.prefix(20))
        summary = Self.describe(mid: mid, spread: spread, digits: priceDigits, bids: bids.total, asks: asks.total)
    }

    /// The price distance on each side of the mid that shows the book well: both sides filled as far as they
    /// allow, without letting a few far-off orders squeeze everything else into the middle.
    var fittedDistance: Double {
        guard let mid else { return 1 }
        func extent(_ side: DepthSide) -> Double? {
            guard let last = side.prices.last else { return nil }
            let far = abs(last - mid)
            let typical = abs(side.prices[(side.prices.count - 1) * 3 / 4] - mid)
            return typical > 0 ? min(far, typical * 3) : far
        }
        let extents = [extent(bids), extent(asks)].compactMap { $0 }
        let near = extents.min() ?? 0, far = extents.max() ?? 0
        let distance = max(near, far / 2) * 1.02
        let smallest = max(abs(mid) * 1e-7, 1e-12)
        return distance > smallest ? distance : max(abs(mid) * 1e-3, smallest)
    }

    private static func digits(for prices: ArraySlice<Double>) -> Int {
        let largest = prices.map(abs).max() ?? 0
        guard largest > 0 else { return 0 }
        // Up to 11 significant digits. With more, any number would look exact within the tolerance.
        let leading = Int(floor(log10(largest))) + 1
        for digits in 0...max(8, 11 - leading) {
            let scale = pow(10, Double(digits))
            // Relative tolerance: a decimal price is never exact in binary.
            if prices.allSatisfy({ abs(($0 * scale).rounded() - $0 * scale) <= abs($0 * scale) * 1e-12 }) { return digits }
        }
        return max(8, 4 - leading)
    }

    private static func describe(mid: Double?, spread: Double?, digits: Int, bids: Double, asks: Double) -> String {
        guard let mid else { return "No orders" }
        let price = DepthFormat.price(mid, digits: spread == nil ? digits : digits + 1)
        let gap = spread.map { ", spread \(DepthFormat.spread($0, digits: digits))" } ?? ""
        return "Mid price \(price)\(gap). Bids \(DepthFormat.size(bids)), asks \(DepthFormat.size(asks))."
    }
}

/// Number formats shared by the depth chart's labels.
enum DepthFormat {
    /// Decimals beyond this are never worth their width.
    private static let mostDigits = 20

    static func price(_ value: Double, digits: Int) -> String {
        guard value.isFinite else { return "—" }
        return value.formatted(.number.precision(.fractionLength(min(max(digits, 0), mostDigits))))
    }

    /// With more decimals than the prices when it would lose more than 1% to rounding.
    static func spread(_ value: Double, digits: Int) -> String {
        var digits = digits
        while digits < mostDigits, value.isFinite {
            let scaled = value * pow(10, Double(digits))
            if abs(scaled.rounded() - scaled) <= abs(scaled) * 0.01 { break }
            digits += 1
        }
        return price(value, digits: digits)
    }

    /// Three significant digits or more, with K, M and B for large sizes.
    static func size(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "—" }
        if value == 0 { return "0" }
        let (scaled, suffix) = compact(value)
        if scaled < 1e-9 { return scaled.formatted(.number.notation(.scientific).precision(.significantDigits(1...3))) }
        let digits = scaled >= 100 ? 1 : scaled >= 1 ? 2 : max(4, 2 - Int(floor(log10(scaled))))
        return scaled.formatted(.number.precision(.fractionLength(digits))) + suffix
    }

    /// An axis tick, with just enough decimals for the step between ticks.
    /// `largest` picks one unit for the whole axis.
    static func sizeTick(_ value: Double, step: Double, largest: Double) -> String {
        if value == 0 { return "0" }
        let (_, suffix) = compact(largest)
        let unit = largest / compact(largest).0
        let scaled = value / unit
        let digits = max(0, Int(-floor(log10(step / unit) + 1e-9)))
        return scaled.formatted(.number.precision(.fractionLength(min(digits, mostDigits)))) + suffix
    }

    /// Signed distance from the mid price.
    static func percent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "—" }
        let percent = fraction * 100
        // Books are often only a few basis points wide.
        let digits = percent == 0 ? 4 : abs(percent) < 0.1 ? min(max(4, 1 - Int(floor(log10(abs(percent))))), mostDigits) : abs(percent) < 1 ? 3 : 2
        return (percent < 0 ? "−" : "+") + abs(percent).formatted(.number.precision(.fractionLength(digits))) + "%"
    }

    private static func compact(_ value: Double) -> (Double, String) {
        switch abs(value) {
        case 1e15...: (value / 1e12, "T")
        case 1e9...: (value / 1e9, "B")
        case 1e6...: (value / 1e6, "M")
        case 1e4...: (value / 1e3, "K")
        default: (value, "")
        }
    }
}
