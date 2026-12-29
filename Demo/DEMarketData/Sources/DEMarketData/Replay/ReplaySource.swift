import DEChartEngine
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

    /// The recording at `interval`. An interval shorter than the recording's own plays the recording as it is.
    /// In a longer one, each candle forms from the recorded candles inside it, tick by tick if `ticksPerCandle` is set.
    public func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> {
        let candles = recordings[symbol]?.candles ?? []
        let ratio = Int(interval.seconds / Self.spacing(of: candles))
        let history = history(of: candles, interval: interval)
        let recorded = ticksPerCandle > 0 && speed > 0
            ? Self.pacedWithTicks(candles, speed: speed, historyCount: history, ticks: ticksPerCandle)
            : Self.paced(candles, time: \.openTime, speed: speed, historyCount: history)
        guard ratio > 1 else { return recorded }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var resampler = CandleResampler(interval: interval)
                for try await candle in recorded { continuation.yield(resampler.receive(candle)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Recorded candles to deliver at once: as much history at every interval, as long as half of the recording is left to play.
    private func history(of candles: [Candle], interval: Interval) -> Int {
        let ratio = Int(interval.seconds / Self.spacing(of: candles))
        return ratio > 1 ? min(historyCount * ratio, max(historyCount, candles.count / 2)) : historyCount
    }

    /// Every recorded candle at `interval`, without pacing.
    public func recordedCandles(_ symbol: MarketSymbol, interval: Interval) -> [Candle] {
        let candles = recordings[symbol]?.candles ?? []
        guard interval.seconds > Self.spacing(of: candles) else { return candles }
        var resampler = CandleResampler(interval: interval)
        var result: [Candle] = []
        for candle in candles {
            let update = resampler.receive(candle)
            if result.last?.openTime == update.openTime { result[result.count - 1] = update } else { result.append(update) }
        }
        return result
    }

    /// Seconds between the recorded candles (gaps only make the distance longer).
    private static func spacing(of candles: [Candle]) -> TimeInterval {
        zip(candles, candles.dropFirst()).map { $1.openTime.timeIntervalSince($0.openTime) }.filter { $0 > 0 }.min() ?? .infinity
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

    /// The engine's path inside a candle (see `ChartCandle.intraCandlePath`), so replay and playback form candles alike.
    public static func intraCandlePath(_ candle: Candle, steps: Int, seed: UInt64) -> [Double] {
        ChartCandle(time: candle.openTime, open: candle.open, high: candle.high, low: candle.low, close: candle.close)
            .intraCandlePath(steps: steps, seed: seed)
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
        book(symbol, candlesFrom: historyCount)
    }

    /// The book in step with `candles(symbol, interval:)`, which gives more history at a longer interval.
    public func book(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<BookUpdate, Error> {
        let candles = recordings[symbol]?.candles ?? []
        return book(symbol, candlesFrom: history(of: candles, interval: interval), stride: max(Int(interval.seconds / Self.spacing(of: candles)), 1))
    }

    /// The books of the whole recording without pacing, made as they are read. With more than `limit`, only every nth,
    /// so they still cover all of it.
    public func recordedBooks(_ symbol: MarketSymbol, limit: Int = .max) -> AnySequence<BookUpdate> {
        let recording = recordings[symbol] ?? Recording()
        let isSynthetic = recording.books.isEmpty && booksPerCandle > 0
        let count = isSynthetic ? recording.candles.count * booksPerCandle : recording.books.count
        let stride = max(1, Int((Double(count) / Double(max(limit, 1))).rounded(.up)))
        guard isSynthetic else { return AnySequence(recording.books.indices.lazy.filter { $0 % stride == 0 }.map { recording.books[$0] }) }
        let books = SyntheticBooks(candles: recording.candles, booksPerCandle: booksPerCandle, ticksPerCandle: max(ticksPerCandle, booksPerCandle))
        return AnySequence {
            var iterator = books.makeIterator(), skipped = 0
            return AnyIterator {
                for _ in 0..<skipped { _ = iterator.next(withLevels: false) }
                skipped = stride - 1
                return iterator.next(withLevels: true)
            }
        }
    }

    private func book(_ symbol: MarketSymbol, candlesFrom history: Int, stride: Int = 1) -> AsyncThrowingStream<BookUpdate, Error> {
        let recording = recordings[symbol] ?? Recording()
        guard recording.books.isEmpty, booksPerCandle > 0 else {
            return Self.paced(recording.books, time: \.time, speed: speed, historyCount: 0)
        }
        return syntheticBook(recording.candles, history: history, stride: stride)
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

/// Merges a stream of candles, including repeated updates of the open one, into candles of a longer interval.
/// Intervals are aligned to UTC, as exchanges do.
struct CandleResampler {
    let interval: Interval
    /// The candles of the current interval that are complete, merged.
    private var closed: Candle?
    private var latest: Candle?

    init(interval: Interval) { self.interval = interval }

    /// Returns the longer candle as it is after this update.
    mutating func receive(_ candle: Candle) -> Candle {
        if let latest, latest.openTime != candle.openTime { closed = merge(closed, latest) }
        latest = candle
        return merge(closed, candle)
    }

    private func merge(_ first: Candle?, _ next: Candle) -> Candle {
        let seconds = interval.seconds
        let start = Date(timeIntervalSince1970: (next.openTime.timeIntervalSince1970 / seconds).rounded(.down) * seconds)
        var merged = next
        merged.openTime = start
        merged.closeTime = start.addingTimeInterval(seconds - 0.001)
        guard let first, first.openTime == start else { return merged }
        merged.open = first.open
        merged.high = max(first.high, next.high)
        merged.low = min(first.low, next.low)
        merged.volume += first.volume
        merged.tradeCount += first.tradeCount
        return merged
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
