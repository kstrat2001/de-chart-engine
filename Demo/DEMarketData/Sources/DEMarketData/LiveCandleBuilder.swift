import Foundation

/// Keeps the forming (newest) candle up to date between candle messages, from the trades stream.
///
/// - A candle message is authoritative: it replaces the forming candle (older candles pass through untouched).
/// - A trade in the forming candle's interval moves `close` to its price, extends `high` and `low`,
///   and adds its size to `volume`.
/// - A trade in a later interval rolls over to a new candle, and so does the clock (`roll(now:)`), even before
///   the exchange's candle message arrives. A rolled candle opens at the previous close (or the first trade's price
///   after a gap) until the authoritative candle replaces it.
/// - Trades without a forming candle to build on are ignored, as are stale and repeated ones.
///
/// Pure value logic, so it's testable without a network.
public struct LiveCandleBuilder: Sendable {
    public let interval: Interval
    public private(set) var current: Candle?
    private var recentTradeIDs: [UInt64] = []
    private static let rememberedTrades = 256
    /// How many intervals the clock may roll over by itself; a longer gap waits for real candles.
    public static let maxClockGap = 3

    public init(interval: Interval) {
        self.interval = interval
    }

    /// Start of the interval containing `date` (exchange intervals are aligned to the Unix epoch).
    public func bucketStart(_ date: Date) -> Date {
        let s = interval.seconds
        return Date(timeIntervalSince1970: (date.timeIntervalSince1970 / s).rounded(.down) * s)
    }

    /// An exchange candle. Always passed on; it replaces the forming candle unless it is an older one.
    public mutating func apply(candle: Candle) {
        if let current, candle.openTime < current.openTime { return }
        current = candle
    }

    /// A trade. Returns the updated forming candle, or nil if the trade changed nothing.
    @discardableResult
    public mutating func apply(trade: Trade) -> Candle? {
        guard var candle = current, !recentTradeIDs.contains(trade.id) else { return nil }
        let bucket = bucketStart(trade.time)
        guard bucket >= candle.openTime else { return nil }
        recentTradeIDs.append(trade.id)
        if recentTradeIDs.count > Self.rememberedTrades { recentTradeIDs.removeFirst(recentTradeIDs.count - Self.rememberedTrades) }

        if bucket > candle.openTime {
            let isNext = bucket == candle.openTime.addingTimeInterval(interval.seconds)
            let open = isNext ? candle.close : trade.price
            candle = Candle(openTime: bucket, closeTime: bucket.addingTimeInterval(interval.seconds - 0.001),
                            open: open, high: max(open, trade.price), low: min(open, trade.price), close: trade.price,
                            volume: trade.size, tradeCount: 1)
        } else {
            candle.close = trade.price
            candle.high = max(candle.high, trade.price)
            candle.low = min(candle.low, trade.price)
            candle.volume += trade.size
            candle.tradeCount += 1
        }
        current = candle
        return candle
    }

    /// Starts the next candle when the clock passes the interval boundary, flat at the last close.
    /// Returns nil if the forming candle is still current or the gap is too long to guess.
    public mutating func roll(now: Date) -> Candle? {
        guard let candle = current else { return nil }
        let bucket = bucketStart(now)
        guard bucket > candle.openTime,
              bucket <= candle.openTime.addingTimeInterval(interval.seconds * Double(Self.maxClockGap)) else { return nil }
        let rolled = Candle(openTime: bucket, closeTime: bucket.addingTimeInterval(interval.seconds - 0.001),
                            open: candle.close, high: candle.close, low: candle.close, close: candle.close,
                            volume: 0, tradeCount: 0)
        current = rolled
        return rolled
    }

    /// Seconds until the forming candle's interval ends, or nil without a forming candle.
    public func secondsUntilRoll(now: Date) -> TimeInterval? {
        current.map { $0.openTime.addingTimeInterval(interval.seconds).timeIntervalSince(now) }
    }
}

/// Thread-safe wrapper around LiveCandleBuilder that coalesces tick updates: however many trades arrive, the
/// forming candle is emitted at most once per flushDelay (about a frame). Candle messages and rollovers are emitted at once.
///
/// State changes and their emissions happen in the same order (emissions are serialized), a pending flush is
/// dropped when an authoritative candle or a rollover supersedes it, and cancel() stops pending flushes when the
/// stream ends.
public final class LiveCandleMerger: @unchecked Sendable {
    private let lock = NSLock()
    /// Serializes emissions so they leave in the order the state changed.
    private let emitLock = NSLock()
    private var builder: LiveCandleBuilder
    private var flushPending = false
    private var flushTask: Task<Void, Never>?
    private var cancelled = false
    private let flushDelay: Duration
    private let emit: @Sendable (Candle) -> Void

    public init(interval: Interval, flushDelay: Duration = .milliseconds(16), emit: @escaping @Sendable (Candle) -> Void) {
        builder = LiveCandleBuilder(interval: interval)
        self.flushDelay = flushDelay
        self.emit = emit
    }

    deinit {
        flushTask?.cancel()
    }

    public var current: Candle? { lock.withLock { builder.current } }

    /// Cancels any pending flush and ignores later updates. Call when the stream ends.
    public func cancel() {
        lock.withLock {
            cancelled = true
            flushPending = false
            flushTask?.cancel()
            flushTask = nil
        }
    }

    public func apply(candle: Candle) {
        emitLock.lock(); defer { emitLock.unlock() }
        let go: Bool = lock.withLock {
            guard !cancelled else { return false }
            builder.apply(candle: candle)
            // The authoritative candle supersedes any coalesced tick update still waiting to be flushed.
            flushPending = false
            flushTask?.cancel()
            flushTask = nil
            return true
        }
        if go { emit(candle) }
    }

    public func apply(trade: Trade) {
        let schedule: Bool = lock.withLock {
            guard !cancelled, builder.apply(trade: trade) != nil, !flushPending else { return false }
            flushPending = true
            return true
        }
        guard schedule else { return }
        let task = Task { [weak self, flushDelay] in
            do { try await Task.sleep(for: flushDelay) } catch { return }
            self?.flush()
        }
        lock.withLock {
            if cancelled || !flushPending { task.cancel() } else { flushTask = task }
        }
    }

    private func flush() {
        emitLock.lock(); defer { emitLock.unlock() }
        let candle: Candle? = lock.withLock {
            defer { flushPending = false; flushTask = nil }
            guard !cancelled, flushPending else { return nil }
            return builder.current
        }
        if let candle { emit(candle) }
    }

    /// Rolls over at the interval boundary if it has passed.
    public func roll(now: Date = .now) {
        emitLock.lock(); defer { emitLock.unlock() }
        let rolled: Candle? = lock.withLock {
            guard !cancelled, let rolled = builder.roll(now: now) else { return nil }
            flushPending = false
            flushTask?.cancel()
            flushTask = nil
            return rolled
        }
        if let rolled { emit(rolled) }
    }

    public func secondsUntilRoll(now: Date = .now) -> TimeInterval? {
        lock.withLock { builder.secondsUntilRoll(now: now) }
    }
}
