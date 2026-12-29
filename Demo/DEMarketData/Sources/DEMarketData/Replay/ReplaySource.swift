import Foundation

/// Plays back recorded or synthetic data through the same protocol as a live source.
/// Useful for tests, demos, offline work, and variable-speed playback.
public struct ReplaySource: MarketDataSource {
    public struct Recording: Sendable {
        public var candles: [Candle]
        public var trades: [Trade]
        public var books: [BookUpdate]

        public init(candles: [Candle] = [], trades: [Trade] = [], books: [BookUpdate] = []) {
            self.candles = candles
            self.trades = trades
            self.books = books
        }
    }

    public let recordings: [MarketSymbol: Recording]
    /// Playback speed relative to real time. 0 plays everything immediately.
    public var speed: Double
    /// Number of leading items delivered immediately as history before pacing starts.
    public var historyCount: Int
    /// Intermediate updates per paced candle: the candle forms tick by tick along a random walk that
    /// stays inside its high and low and ends at its close. 0 delivers each candle whole.
    public var ticksPerCandle: Int
    /// Synthetic order books per candle (see `SyntheticBooks`) for recordings that have none. 0 leaves the book empty.
    public var booksPerCandle: Int

    public init(recordings: [MarketSymbol: Recording], speed: Double = 0, historyCount: Int = 0, ticksPerCandle: Int = 0, booksPerCandle: Int = 0) {
        self.recordings = recordings
        self.speed = speed
        self.historyCount = historyCount
        self.ticksPerCandle = ticksPerCandle
        self.booksPerCandle = booksPerCandle
    }

    public func symbols() async throws -> [MarketSymbol] {
        recordings.keys.sorted { $0.id < $1.id }
    }

    /// TODO: resample when `interval` differs from the recording's interval.
    public func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> {
        let candles = recordings[symbol]?.candles ?? []
        guard ticksPerCandle > 0, speed > 0 else {
            return Self.paced(candles, time: \.openTime, speed: speed, historyCount: historyCount)
        }
        return Self.pacedWithTicks(candles, speed: speed, historyCount: historyCount, ticks: ticksPerCandle)
    }

    /// History whole, then each later candle as `ticks` partial updates spread over its time slot.
    static func pacedWithTicks(_ candles: [Candle], speed: Double, historyCount: Int, ticks: Int) -> AsyncThrowingStream<Candle, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                // Paced against deadlines, so late wake-ups don't add up and the book stays in step with the candles.
                let clock = ContinuousClock()
                var due = clock.now
                for (i, candle) in candles.enumerated() {
                    if i < historyCount || i == 0 {
                        continuation.yield(candle)
                        continue
                    }
                    let slot = candle.openTime.timeIntervalSince(candles[i - 1].openTime) / speed
                    let path = intraCandlePath(candle, steps: ticks, seed: UInt64(truncatingIfNeeded: i))
                    for partial in partialCandles(candle, along: path) {
                        due += .seconds(slot / Double(ticks))
                        do { try await clock.sleep(until: due) } catch { continuation.finish(); return }
                        continuation.yield(partial)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A random walk of `steps + 1` prices that starts at the open, ends at the close, reaches exactly the
    /// candle's high and low, and never leaves them. Deterministic for a given seed.
    public static func intraCandlePath(_ candle: Candle, steps: Int, seed: UInt64) -> [Double] {
        let n = max(steps, 1)
        guard n >= 3, candle.high > candle.low else {
            return (0...n).map { $0 == n ? candle.close : candle.open }
        }
        var rng = SplitMix64(seed: seed &* 0x9E37_79B9 &+ UInt64(bitPattern: Int64(candle.openTime.timeIntervalSince1970)))
        // Visit the low then the high, or the other way round, at random moments between open and close.
        let lowFirst = Bool.random(using: &rng)
        let i1 = Int.random(in: 1...(n - 2), using: &rng)
        let i2 = Int.random(in: (i1 + 1)...(n - 1), using: &rng)
        let anchors: [(Int, Double)] = [(0, candle.open), (i1, lowFirst ? candle.low : candle.high),
                                        (i2, lowFirst ? candle.high : candle.low), (n, candle.close)]
        let span = candle.high - candle.low
        var path = [Double](repeating: candle.open, count: n + 1)
        for (a, b) in zip(anchors, anchors.dropFirst()) {
            let length = b.0 - a.0
            // A bridge: cumulative random steps minus their straight-line drift, so the walk lands on the anchor.
            var walk = [0.0]
            for _ in 0..<length { walk.append(walk.last! + Double.random(in: -1...1, using: &rng)) }
            let drift = walk.last!
            for j in 0...length {
                let t = Double(j) / Double(length)
                let bridge = (walk[j] - drift * t) * span * 0.12
                let value = a.1 + (b.1 - a.1) * t + bridge
                path[a.0 + j] = min(max(value, candle.low), candle.high)
            }
            path[b.0] = b.1
        }
        path[0] = candle.open
        path[n] = candle.close
        return path
    }

    /// The candle as it forms along `path`: one update per step after the open, the last equal to `candle`.
    static func partialCandles(_ candle: Candle, along path: [Double]) -> [Candle] {
        let n = path.count - 1
        guard n >= 1 else { return [candle] }
        var high = candle.open, low = candle.open
        return (1...n).map { k in
            high = max(high, path[k])
            low = min(low, path[k])
            if k == n { return candle }
            var partial = candle
            partial.high = high
            partial.low = low
            partial.close = path[k]
            partial.volume = candle.volume * Double(k) / Double(n)
            partial.tradeCount = candle.tradeCount * k / n
            return partial
        }
    }

    public func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error> {
        Self.paced(recordings[symbol]?.trades ?? [], time: \.time, speed: speed, historyCount: 0)
    }

    public func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> {
        let recording = recordings[symbol] ?? Recording()
        guard recording.books.isEmpty, booksPerCandle > 0 else {
            return Self.paced(recording.books, time: \.time, speed: speed, historyCount: 0)
        }
        return syntheticBook(recording.candles)
    }

    static func paced<T: Sendable>(_ items: [T], time: KeyPath<T, Date> & Sendable, speed: Double, historyCount: Int) -> AsyncThrowingStream<T, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for (i, item) in items.enumerated() {
                        if speed > 0, i >= historyCount, i > 0 {
                            let gap = item[keyPath: time].timeIntervalSince(items[i - 1][keyPath: time]) / speed
                            if gap > 0 { try await Task.sleep(for: .seconds(gap)) }
                        }
                        continuation.yield(item)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension ReplaySource {
    /// A deterministic random-walk market for demos and tests.
    public static func synthetic(
        symbols: [(MarketSymbol, Double)] = [(MarketSymbol("BTC"), 47_000), (MarketSymbol("ETH"), 2_400)],
        interval: Interval = .m1,
        count: Int = 600,
        start: Date = Date(timeIntervalSince1970: 1_800_000_000),
        seed: UInt64 = 42,
        speed: Double = 0,
        historyCount: Int = 0,
        ticksPerCandle: Int = 0,
        booksPerCandle: Int = 0
    ) -> ReplaySource {
        var rng = SplitMix64(seed: seed)
        var recordings: [MarketSymbol: Recording] = [:]
        for (symbol, startPrice) in symbols {
            var candles: [Candle] = []
            var trades: [Trade] = []
            candles.reserveCapacity(count)
            var price = startPrice
            for i in 0..<count {
                let openTime = start.addingTimeInterval(Double(i) * interval.seconds)
                let open = price
                var high = open
                var low = open
                for _ in 0..<8 {
                    price *= 1 + Double.random(in: -0.0012...0.0012, using: &rng)
                    high = max(high, price)
                    low = min(low, price)
                }
                let volume = Double.random(in: 1...60, using: &rng)
                candles.append(Candle(openTime: openTime, closeTime: openTime.addingTimeInterval(interval.seconds - 0.001),
                                      open: open, high: high, low: low, close: price, volume: volume,
                                      tradeCount: Int.random(in: 10...400, using: &rng)))
                trades.append(Trade(time: openTime.addingTimeInterval(interval.seconds - 1), price: price,
                                    size: volume / 10, side: price >= open ? .buy : .sell, id: UInt64(i)))
            }
            recordings[symbol] = Recording(candles: candles, trades: trades)
        }
        return ReplaySource(recordings: recordings, speed: speed, historyCount: historyCount, ticksPerCandle: ticksPerCandle, booksPerCandle: booksPerCandle)
    }
}

/// Small seedable generator so synthetic data is reproducible.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
