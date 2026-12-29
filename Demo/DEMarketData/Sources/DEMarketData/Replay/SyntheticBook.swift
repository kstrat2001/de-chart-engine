import Foundation
import os

/// Makes plausible order books around a price, the same ones for the same seed.
///
/// Every price has its own resting size, which changes now and then at its own pace. So when the market moves, the book
/// slides past levels that stay where they are, as a real one does. Sizes grow away from the touch, with walls at round prices.
struct SyntheticBook {
    let tick: Double
    let levels: Int
    private let seed: UInt64
    /// Typical size of a level: about 50,000 in the quote currency.
    private let unit: Double
    private var step = 0

    init(price: Double, seed: UInt64, levels: Int = 60) {
        self.seed = seed
        self.levels = levels
        let isValid = price.isFinite && price > 0
        unit = isValid ? 50_000 / price : 1
        // One hundredth of a percent, rounded to 1, 2 or 5: coarse enough that a minute's move stays inside the book.
        let raw = isValid ? price * 1e-4 : 1
        let base = pow(10, floor(log10(raw)))
        let mantissa = raw / base
        tick = (mantissa < 1.5 ? 1 : mantissa < 3.5 ? 2 : mantissa < 7.5 ? 5 : 10) * base
    }

    mutating func next(price: Double, time: Date) -> BookUpdate {
        step += 1
        guard price.isFinite, price > 0, price / tick < 1e12 else { return BookUpdate(time: time, bids: [], asks: []) }
        let last = Int((price / tick).rounded(.down))
        // Mostly one tick wide, sometimes two or three.
        let extra = [0, 0, 0, 0, 0, 1, 1, 2][Int(noise(step / 6, 11) * 8)]
        // The last trade sits at the bid or at the ask, whichever rounding put it nearer to.
        let bid = last - extra / 2, ask = last + 1 + (extra - extra / 2)
        return BookUpdate(time: time, bids: side(from: bid, by: -1), asks: side(from: ask, by: 1))
    }

    private func side(from start: Int, by direction: Int) -> [BookLevel] {
        var result: [BookLevel] = []
        result.reserveCapacity(levels)
        var index = start
        while result.count < levels {
            defer { index += direction }
            let distance = abs(index - start)
            // Each price renews its size every 4 to 40 updates.
            let period = 4 + Int(noise(index, 1) * 36)
            let epoch = (step + Int(noise(index, 2) * Double(period))) / period
            if distance > 0, noise(index, 100 + epoch * 7) < 0.1 { continue } // nobody quotes here for now
            let depth = 0.25 + 1.5 * Double(distance) / Double(levels)
            let wall = index % 20 == 0 ? 5.0 : index % 10 == 0 ? 2.5 : 1
            let resting = 0.15 + 2 * pow(noise(index, 3), 2), flicker = 0.7 + 0.6 * noise(index, 101 + epoch * 7)
            let size = resting * flicker * depth * wall
            result.append(BookLevel(price: rounded(Double(index) * tick), size: size * unit, orders: 1 + Int(size * 4)))
        }
        return result
    }

    /// Without the binary residue of index * 0.1.
    private func rounded(_ price: Double) -> Double {
        let scale = pow(10, max(0, -floor(log10(tick) + 1e-9)))
        return (price * scale).rounded() / scale
    }

    /// 0..<1 for a price or step and a purpose.
    private func noise(_ i: Int, _ salt: Int) -> Double {
        var rng = SplitMix64(seed: seed ^ UInt64(bitPattern: Int64(i)) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(bitPattern: Int64(salt)) &* 0xD6E8_FEB8_6659_FD93)
        return Double(rng.next() >> 11) / Double(1 << 53)
    }
}

/// The last candle update each symbol's candle stream delivered, so a replay's book can quote around the same price.
/// Shared by copies of a ReplaySource.
final class ReplayTape: Sendable {
    struct Entry: Sendable {
        var candle: Candle
        /// When this candle's first update arrived.
        var began: ContinuousClock.Instant
    }
    private let entries = OSAllocatedUnfairLock(initialState: [MarketSymbol: Entry]())

    func latest(_ symbol: MarketSymbol) -> Candle? { entries.withLock { $0[symbol]?.candle } }
    func entry(_ symbol: MarketSymbol) -> Entry? { entries.withLock { $0[symbol] } }

    private func record(_ candle: Candle, _ symbol: MarketSymbol) {
        let now = ContinuousClock.now
        entries.withLock { entries in
            let began = entries[symbol].flatMap { $0.candle.openTime == candle.openTime ? $0.began : nil }
            entries[symbol] = Entry(candle: candle, began: began ?? now)
        }
    }

    /// Passes a candle stream through, noting every update.
    func following(_ stream: AsyncThrowingStream<Candle, Error>, _ symbol: MarketSymbol) -> AsyncThrowingStream<Candle, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await candle in stream {
                        self.record(candle, symbol)
                        continuation.yield(candle)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension ReplaySource {
    /// Real time between two books of a paced replay.
    static let bookInterval = Duration.milliseconds(100)

    /// Books for a recording that has none. Paced, they quote around the candle stream's latest price until the consumer
    /// stops, or around the last historical close while no candle stream runs. Without pacing there is one per candle, at its close.
    func syntheticBooks(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> {
        let candles = recordings[symbol]?.candles ?? []
        guard let start = candles.isEmpty ? nil : candles[min(max(historyCount, 1), candles.count) - 1] else {
            return AsyncThrowingStream { $0.finish() }
        }
        let speed = speed, tape = tape
        return AsyncThrowingStream(bufferingPolicy: speed > 0 ? .bufferingNewest(1) : .unbounded) { continuation in
            let task = Task {
                var book = SyntheticBook(price: start.close, seed: UInt64(bitPattern: Int64(symbol.id.utf8.reduce(7) { $0 &* 31 &+ Int($1) })))
                guard speed > 0 else {
                    for candle in candles { continuation.yield(book.next(price: candle.close, time: candle.closeTime)) }
                    continuation.finish()
                    return
                }
                while !Task.isCancelled {
                    var candle = start, elapsed = 0.0
                    if let entry = tape.entry(symbol) {
                        candle = entry.candle
                        elapsed = (ContinuousClock.now - entry.began) / .seconds(1) * speed
                    }
                    let length = max(candle.closeTime.timeIntervalSince(candle.openTime), 0)
                    continuation.yield(book.next(price: candle.close, time: candle.openTime.addingTimeInterval(min(elapsed, length))))
                    try? await Task.sleep(for: Self.bookInterval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
