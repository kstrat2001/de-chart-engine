import Foundation
import Testing
@testable import DEMarketData

@Suite struct ReplaySourceTests {
    let btc = MarketSymbol("BTC")

    @Test func syntheticIsDeterministicAndValid() {
        let a = ReplaySource.synthetic(count: 50, seed: 7)
        let b = ReplaySource.synthetic(count: 50, seed: 7)
        let c = ReplaySource.synthetic(count: 50, seed: 8)
        let candles = a.recordings[btc]!.candles
        #expect(candles == b.recordings[btc]!.candles)
        #expect(candles != c.recordings[btc]!.candles)
        #expect(candles.count == 50)
        for (i, candle) in candles.enumerated() {
            #expect(candle.high >= max(candle.open, candle.close))
            #expect(candle.low <= min(candle.open, candle.close))
            if i > 0 {
                #expect(candle.open == candles[i - 1].close)
                #expect(candle.openTime.timeIntervalSince(candles[i - 1].openTime) == 60)
            }
        }
    }

    @Test func listsSymbols() async throws {
        let source = ReplaySource.synthetic(count: 5)
        #expect(try await source.symbols().map(\.id) == ["BTC", "ETH"])
    }

    @Test func playsAllCandlesInOrderAtSpeedZero() async throws {
        let source = ReplaySource.synthetic(count: 120)
        var received: [Candle] = []
        for try await candle in source.candles(btc, interval: .m1) { received.append(candle) }
        #expect(received == source.recordings[btc]!.candles)
    }

    @Test func pacesAfterHistory() async throws {
        // 1-minute candles at 6000x: about 10 ms per candle after the 10 history candles.
        let source = ReplaySource.synthetic(count: 15, speed: 6_000, historyCount: 10)
        let clock = ContinuousClock()
        var count = 0
        let elapsed = try await clock.measure {
            for try await _ in source.candles(btc, interval: .m1) { count += 1 }
        }
        #expect(count == 15)
        #expect(elapsed >= .milliseconds(40))
    }

    @Test func unknownSymbolFinishesEmpty() async throws {
        let source = ReplaySource.synthetic(count: 5)
        var count = 0
        for try await _ in source.candles(MarketSymbol("NOPE"), interval: .m1) { count += 1 }
        #expect(count == 0)
    }
}

@Suite struct ResamplingTests {
    let btc = MarketSymbol("BTC")

    @Test func recordedCandlesAggregateTheRecording() {
        // Starts 20 minutes into an hour, so the first hour is a partial one.
        let source = ReplaySource.synthetic(count: 200, seed: 7)
        let minutes = source.recordings[btc]!.candles
        let hours = source.recordedCandles(btc, interval: .h1)
        #expect(hours.map(\.tradeCount).reduce(0, +) == minutes.map(\.tradeCount).reduce(0, +))
        #expect(hours.first?.open == minutes.first?.open && hours.last?.close == minutes.last?.close)
        for hour in hours {
            #expect(hour.openTime.timeIntervalSince1970.truncatingRemainder(dividingBy: 3_600) == 0)
            let inside = minutes.filter { $0.openTime >= hour.openTime && $0.openTime <= hour.closeTime }
            #expect(hour.open == inside.first?.open && hour.close == inside.last?.close)
            #expect(hour.high == inside.map(\.high).max() && hour.low == inside.map(\.low).min())
            #expect(abs(hour.volume - inside.map(\.volume).reduce(0, +)) < 1e-9)
        }
        #expect(source.recordedCandles(btc, interval: .m1) == minutes)
        #expect(source.recordedCandles(MarketSymbol("NOPE"), interval: .h1).isEmpty)
    }

    @Test func theStreamFormsLongCandlesFromTicks() async throws {
        let source = ReplaySource.synthetic(count: 30, seed: 1, speed: 60_000, historyCount: 5, ticksPerCandle: 4)
        var updates: [Candle] = []
        for try await candle in source.candles(btc, interval: .m5) { updates.append(candle) }
        var final: [Candle] = []
        for u in updates {
            if let last = final.last, last.openTime == u.openTime {
                // One candle only grows: ticks of a minute replace each other instead of adding up.
                #expect(u.high >= last.high && u.low <= last.low && u.volume >= last.volume && u.open == last.open)
                final[final.count - 1] = u
            } else { final.append(u) }
        }
        #expect(final == source.recordedCandles(btc, interval: .m5))
        #expect(updates.count == 15 + 15 * 4)   // half of the recording as history, the rest in 4 ticks each
    }
}
