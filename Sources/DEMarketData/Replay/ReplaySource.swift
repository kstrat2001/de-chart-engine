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

    public init(recordings: [MarketSymbol: Recording], speed: Double = 0, historyCount: Int = 0) {
        self.recordings = recordings
        self.speed = speed
        self.historyCount = historyCount
    }

    public func symbols() async throws -> [MarketSymbol] {
        recordings.keys.sorted { $0.id < $1.id }
    }

    /// TODO: resample when `interval` differs from the recording's interval.
    public func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> {
        Self.paced(recordings[symbol]?.candles ?? [], time: \.openTime, speed: speed, historyCount: historyCount)
    }

    public func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error> {
        Self.paced(recordings[symbol]?.trades ?? [], time: \.time, speed: speed, historyCount: 0)
    }

    public func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> {
        Self.paced(recordings[symbol]?.books ?? [], time: \.time, speed: speed, historyCount: 0)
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
        historyCount: Int = 0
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
        return ReplaySource(recordings: recordings, speed: speed, historyCount: historyCount)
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
