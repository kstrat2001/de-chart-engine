import Foundation

extension ChartCandle {
    /// A believable price path inside this candle, for replaying it when only its open, high, low and close are known.
    ///
    /// Returns `steps + 1` prices: a random walk that starts at the open, touches the high and the low exactly,
    /// never leaves them, and ends at the close. The shorter route is the likelier one, so a strong up candle usually
    /// visits its low first. The same candle and seed always give the same path. Below 3 steps there is no room for
    /// both extremes: the path stays at the open and ends at the close.
    public func intraCandlePath(steps: Int, seed: UInt64) -> [Double] {
        let n = min(max(steps, 1), 1 << 20)
        let top = max(high, open, close), bottom = min(low, open, close)
        let span = top - bottom
        guard n >= 3, span > 0, span.isFinite else { return (0...n).map { $0 == n ? close : open } }

        var rng = SeededGenerator(seed: seed &* 0x9E37_79B9 &+ time.timeIntervalSince1970.bitPattern)
        let viaLow = pow((open - bottom + top - close) / span + 1, 4)
        let viaHigh = pow((top - open + close - bottom) / span + 1, 4)
        let lowFirst = Double.random(in: 0..<1, using: &rng) * (viaLow + viaHigh) < viaHigh
        let first = Int.random(in: 1...(n - 2), using: &rng)
        let second = Int.random(in: (first + 1)...(n - 1), using: &rng)
        let anchors = [(0, open), (first, lowFirst ? bottom : top), (second, lowFirst ? top : bottom), (n, close)]
        // A walk of n steps spreads with √n. Scale it back, so a fine path is as rough as a coarse one.
        let roughness = span * 0.12 * min(1, (40 / Double(n)).squareRoot())

        var path = [Double](repeating: open, count: n + 1)
        for (a, b) in zip(anchors, anchors.dropFirst()) {
            let length = b.0 - a.0
            // A bridge: cumulative random steps minus their straight-line drift, so the walk lands on the anchor.
            var walk = [0.0]
            walk.reserveCapacity(length + 1)
            for _ in 0..<length { walk.append(walk[walk.count - 1] + Double.random(in: -1...1, using: &rng)) }
            for j in 1..<max(length, 1) {
                let t = Double(j) / Double(length)
                var value = a.1 + (b.1 - a.1) * t + (walk[j] - walk[length] * t) * roughness
                // Bounce off the extremes instead of sticking to them.
                if value > top { value = 2 * top - value }
                if value < bottom { value = 2 * bottom - value }
                path[a.0 + j] = min(max(value, bottom), top)
            }
            path[b.0] = b.1
        }
        return path
    }
}

/// One candle's life from open to close: what the candle looks like at any fraction of its time.
struct CandleFormation {
    /// Points along the generated path of a whole candle.
    static let steps = 240

    let candle: ChartCandle
    /// Ascending fractions of the candle's time, starting at 0, with the state of the candle at each.
    private var fractions: [Double] = []
    private var prices: [Double] = []
    private var highs: [Double] = []
    private var lows: [Double] = []
    private var volumes: [Double] = []
    /// Prices move between points of a path; between trades the price is the last trade's.
    private let interpolates: Bool

    /// The candle along a generated path.
    init(candle: ChartCandle, seed: UInt64) {
        self.candle = candle
        interpolates = true
        let path = candle.intraCandlePath(steps: Self.steps, seed: seed)
        reserve(path.count)
        for (i, price) in path.enumerated() {
            let t = Double(i) / Double(Self.steps)
            append(t, price: price, volume: t)
        }
        scaleVolumes()
    }

    /// The candle along finer data: `parts` are the finer candles (or trades, with a `partDuration` of 0) that start
    /// inside this candle's `duration` seconds. Nil when there are none.
    init?(candle: ChartCandle, parts: ArraySlice<ChartCandle>, partDuration: TimeInterval, duration: TimeInterval, seed: UInt64) {
        guard !parts.isEmpty, duration > 0 else { return nil }
        self.candle = candle
        interpolates = partDuration > 0
        append(0, price: candle.open, volume: 0)
        let hasVolume = parts.contains { $0.volume > 0 && $0.volume.isFinite }
        let steps = min(max(Self.steps / parts.count, 4), Self.steps)
        reserve(partDuration > 0 ? parts.count * (steps + 2) : parts.count)
        var traded = 0.0
        for part in parts {
            let start = part.time.timeIntervalSince(candle.time) / duration
            // Nothing traded since the part before: without this point, the price would drift toward the next one early.
            if interpolates, let price = prices.last { append(start, price: price, volume: hasVolume ? traded : start) }
            let volume = part.volume.isFinite ? max(part.volume, 0) : 0
            if partDuration > 0 {
                let length = partDuration / duration
                for (i, price) in part.intraCandlePath(steps: steps, seed: seed).enumerated() {
                    let t = Double(i) / Double(steps)
                    append(min(start + length * t, 1), price: price, volume: hasVolume ? traded + volume * t : start + length * t)
                }
            } else {
                append(start, price: part.close, volume: hasVolume ? traded + volume : start)
            }
            traded += volume
        }
        scaleVolumes()
    }

    private mutating func reserve(_ count: Int) {
        fractions.reserveCapacity(count + 1)
        prices.reserveCapacity(count + 1)
        highs.reserveCapacity(count + 1)
        lows.reserveCapacity(count + 1)
        volumes.reserveCapacity(count + 1)
    }

    private mutating func append(_ fraction: Double, price: Double, volume: Double) {
        // Finer data may disagree with the candle; the candle's own range wins.
        let price = min(max(price, min(candle.low, candle.open, candle.close)), max(candle.high, candle.open, candle.close))
        fractions.append(max(fraction, fractions.last ?? 0))
        prices.append(price)
        highs.append(max(highs.last ?? price, price))
        lows.append(min(lows.last ?? price, price))
        volumes.append(volume)
    }

    /// Volume grows to exactly the candle's own, whatever the finer data adds up to.
    private mutating func scaleVolumes() {
        let total = volumes.last ?? 0
        let volume = candle.volume.isFinite ? max(candle.volume, 0) : 0
        let scale = total > 0 ? volume / total : 0
        for i in volumes.indices { volumes[i] = min(volumes[i] * scale, volume) }
    }

    /// The candle as it looked at `fraction` of its time: only its open at 0, exactly the real candle from 1 on.
    func candle(at fraction: Double) -> ChartCandle {
        guard fraction < 1 else { return candle }
        let f = max(fraction, 0)
        // The last point at or before f.
        var low = 0, high = fractions.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if fractions[middle] <= f { low = middle } else { high = middle }
        }
        var price = prices[low], volume = volumes[low]
        if interpolates, low + 1 < fractions.count, fractions[low + 1] > fractions[low] {
            let t = (f - fractions[low]) / (fractions[low + 1] - fractions[low])
            price += (prices[low + 1] - price) * t
            volume += (volumes[low + 1] - volume) * t
        }
        return ChartCandle(time: candle.time, open: candle.open, high: max(highs[low], price), low: min(lows[low], price),
                           close: price, volume: volume)
    }
}

/// SplitMix64, so a path depends only on its seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
