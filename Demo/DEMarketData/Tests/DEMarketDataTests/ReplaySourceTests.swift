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
