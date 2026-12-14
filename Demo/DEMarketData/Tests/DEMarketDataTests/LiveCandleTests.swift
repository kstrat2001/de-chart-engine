import Foundation
import Testing
@testable import DEMarketData

@Suite struct LiveCandleBuilderTests {
    // 2026-12-14 15:00:00 UTC, a minute boundary.
    let t0 = Date(timeIntervalSince1970: 1_797_260_400)

    func candle(_ offset: Double, open: Double, high: Double, low: Double, close: Double, volume: Double = 1) -> Candle {
        let open_ = t0.addingTimeInterval(offset * 60)
        return Candle(openTime: open_, closeTime: open_.addingTimeInterval(59.999), open: open, high: high, low: low, close: close, volume: volume, tradeCount: 1)
    }

    func trade(_ seconds: Double, _ price: Double, size: Double = 1, id: UInt64) -> Trade {
        Trade(time: t0.addingTimeInterval(seconds), price: price, size: size, side: .buy, id: id)
    }

    func builder(_ candles: Candle...) -> LiveCandleBuilder {
        var b = LiveCandleBuilder(interval: .m1)
        for c in candles { b.apply(candle: c) }
        return b
    }

    @Test func tradesMoveCloseExtendRangeAndAccumulateVolume() {
        var b = builder(candle(0, open: 100, high: 101, low: 99, close: 100, volume: 5))
        let up = b.apply(trade: trade(10, 103, size: 2, id: 1))
        #expect(up?.close == 103 && up?.high == 103 && up?.low == 99 && up?.open == 100)
        #expect(up?.volume == 7)
        let down = b.apply(trade: trade(20, 97, size: 1, id: 2))
        #expect(down?.close == 97 && down?.high == 103 && down?.low == 97 && down?.volume == 8)
        #expect(down?.tradeCount == 3)
    }

    @Test func tradeInsideTheRangeOnlyMovesTheClose() {
        var b = builder(candle(0, open: 100, high: 105, low: 95, close: 100))
        let updated = b.apply(trade: trade(5, 101, id: 1))
        #expect(updated?.close == 101 && updated?.high == 105 && updated?.low == 95)
    }

    @Test func repeatedAndStaleTradesAreIgnored() {
        var b = builder(candle(0, open: 100, high: 101, low: 99, close: 100), candle(1, open: 100, high: 100, low: 100, close: 100))
        #expect(b.apply(trade: trade(61, 102, id: 1)) != nil)
        #expect(b.apply(trade: trade(62, 105, id: 1)) == nil)       // same id again
        #expect(b.apply(trade: trade(30, 50, id: 2)) == nil)        // belongs to the previous minute
        #expect(b.current?.close == 102 && b.current?.low == 100)
    }

    @Test func tradesWithoutAFormingCandleAreIgnored() {
        var b = LiveCandleBuilder(interval: .m1)
        #expect(b.apply(trade: trade(1, 100, id: 1)) == nil)
        #expect(b.current == nil)
    }

    @Test func candleMessageIsAuthoritative() {
        var b = builder(candle(0, open: 100, high: 101, low: 99, close: 100))
        b.apply(trade: trade(5, 120, id: 1))                         // a stray tick
        b.apply(candle: candle(0, open: 100, high: 102, low: 99, close: 101, volume: 9))
        #expect(b.current?.high == 102 && b.current?.close == 101 && b.current?.volume == 9)
        b.apply(candle: candle(-1, open: 1, high: 1, low: 1, close: 1))   // an older candle never replaces it
        #expect(b.current?.open == 100)
    }

    @Test func aTradeInTheNextIntervalRollsOverFromThePreviousClose() {
        var b = builder(candle(0, open: 100, high: 101, low: 99, close: 100.5))
        let next = b.apply(trade: trade(61, 102, size: 3, id: 1))
        #expect(next?.openTime == t0.addingTimeInterval(60))
        #expect(next?.open == 100.5 && next?.close == 102 && next?.high == 102 && next?.low == 100.5)
        #expect(next?.volume == 3 && next?.tradeCount == 1)
    }

    @Test func aTradeAfterAGapOpensAtItsOwnPrice() {
        var b = builder(candle(0, open: 100, high: 101, low: 99, close: 100))
        let later = b.apply(trade: trade(60 * 5 + 1, 130, id: 1))
        #expect(later?.open == 130 && later?.low == 130 && later?.high == 130)
    }

    @Test func clockRollsOverBeforeTheExchangeSendsTheCandle() {
        var b = builder(candle(0, open: 100, high: 101, low: 99, close: 100.25))
        #expect(b.roll(now: t0.addingTimeInterval(59.9)) == nil)
        let rolled = b.roll(now: t0.addingTimeInterval(60.1))
        #expect(rolled?.openTime == t0.addingTimeInterval(60))
        #expect(rolled?.open == 100.25 && rolled?.close == 100.25 && rolled?.high == 100.25 && rolled?.low == 100.25)
        #expect(b.roll(now: t0.addingTimeInterval(61)) == nil)       // only once per boundary
        // The exchange's own candle then replaces the placeholder, and trades keep building on it.
        b.apply(candle: candle(1, open: 100.25, high: 100.5, low: 100.25, close: 100.4))
        #expect(b.apply(trade: trade(70, 100.9, id: 1))?.high == 100.9)
    }

    @Test func clockDoesNotInventCandlesAcrossALongGap() {
        var b = builder(candle(0, open: 100, high: 101, low: 99, close: 100))
        #expect(b.roll(now: t0.addingTimeInterval(60 * 30)) == nil)
    }

    @Test func secondsUntilRollCountsDownToTheBoundary() {
        let b = builder(candle(0, open: 100, high: 101, low: 99, close: 100))
        #expect(abs(b.secondsUntilRoll(now: t0.addingTimeInterval(45))! - 15) < 1e-9)
    }

    @Test func mergerCoalescesBurstsOfTrades() async throws {
        final class Box: @unchecked Sendable { var seen: [Candle] = []; let lock = NSLock() }
        let box = Box()
        let merger = LiveCandleMerger(interval: .m1, flushDelay: .milliseconds(40)) { c in box.lock.withLock { box.seen.append(c) } }
        merger.apply(candle: candle(0, open: 100, high: 101, low: 99, close: 100))
        for i in 0..<50 { merger.apply(trade: trade(1 + Double(i) * 0.1, 100 + Double(i) * 0.01, id: UInt64(i))) }
        try await Task.sleep(for: .milliseconds(200))
        let seen = box.lock.withLock { box.seen }
        #expect(seen.count == 2)                                    // the candle message, then one coalesced update
        #expect(seen.last?.close == 100.49)
        #expect(seen.last?.tradeCount == 51)
    }
}

@Suite struct IntraCandlePathTests {
    let candle = Candle(openTime: Date(timeIntervalSince1970: 1_797_260_400), closeTime: Date(timeIntervalSince1970: 1_797_260_459.999),
                        open: 100, high: 106, low: 97, close: 103, volume: 12, tradeCount: 30)

    @Test func walkStartsAtOpenEndsAtCloseAndStaysInsideTheRange() {
        for seed in 0..<50 as Range<UInt64> {
            let path = ReplaySource.intraCandlePath(candle, steps: 40, seed: seed)
            #expect(path.count == 41)
            #expect(path.first == 100 && path.last == 103)
            #expect(path.allSatisfy { $0 >= 97 && $0 <= 106 })
            #expect(path.max() == 106 && path.min() == 97)
        }
    }

    @Test func walkIsDeterministicPerSeedAndVariesAcrossSeeds() {
        #expect(ReplaySource.intraCandlePath(candle, steps: 40, seed: 3) == ReplaySource.intraCandlePath(candle, steps: 40, seed: 3))
        #expect(ReplaySource.intraCandlePath(candle, steps: 40, seed: 3) != ReplaySource.intraCandlePath(candle, steps: 40, seed: 4))
    }

    @Test func partialCandlesGrowIntoTheFinalCandle() {
        let path = ReplaySource.intraCandlePath(candle, steps: 40, seed: 9)
        let partials = ReplaySource.partialCandles(candle, along: path)
        #expect(partials.count == 40)
        #expect(partials.last == candle)
        var high = candle.open, low = candle.open
        for (i, p) in partials.enumerated() {
            #expect(p.open == 100 && p.openTime == candle.openTime)
            #expect(p.high >= high && p.low <= low)               // the range only widens
            #expect(p.high >= max(p.open, p.close) && p.low <= min(p.open, p.close))
            #expect(p.high <= 106 && p.low >= 97)
            if i < 39 { #expect(p.close == path[i + 1]) }
            high = p.high; low = p.low
        }
    }

    @Test func flatCandlesDoNotCrash() {
        var flat = candle
        flat.high = 100; flat.low = 100; flat.close = 100
        #expect(ReplaySource.intraCandlePath(flat, steps: 5, seed: 1).allSatisfy { $0 == 100 })
        #expect(ReplaySource.intraCandlePath(candle, steps: 2, seed: 1).count == 3)
    }

    @Test func pacedSourceDeliversTicksThenTheFinalCandle() async throws {
        let source = ReplaySource.synthetic(count: 4, seed: 1, speed: 6000, historyCount: 2, ticksPerCandle: 5)
        var received: [Candle] = []
        for try await c in source.candles(MarketSymbol("BTC"), interval: .m1) { received.append(c) }
        #expect(received.count == 2 + 2 * 5)
        #expect(received[2].openTime == received[6].openTime)     // ticks of one candle share its open time
        #expect(received[6] == source.recordings[MarketSymbol("BTC")]!.candles[2])
        #expect(received.last == source.recordings[MarketSymbol("BTC")]!.candles[3])
    }
}
