import DEChartEngine
import DEMarketData
import SwiftUI
import Testing
@testable import DEChart

private struct FailingBookSource: MarketDataSource {
    struct Failure: Error {}
    func symbols() async throws -> [MarketSymbol] { [] }
    func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> { AsyncThrowingStream { $0.finish() } }
    func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error> { AsyncThrowingStream { $0.finish() } }
    func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> {
        AsyncThrowingStream {
            $0.yield(BookUpdate(time: .distantPast, bids: [BookLevel(price: 99, size: 1, orders: 1)], asks: []))
            $0.finish(throwing: Failure())
        }
    }
}

@MainActor @Suite struct DepthPaneTests {
    private func wait(upTo seconds: Double = 20, until done: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// At every interval the book quotes around the chart's price, at the chart's time.
    @Test(arguments: [Interval.m1, .m5, .h1]) func theReplaysBookKeepsUpWithTheChart(interval: Interval) async throws {
        let model = ChartModel(sourceKind: .replay, makeSource: AppEnvironment.makeSource)
        model.interval = interval
        model.start()
        func gap() -> (price: Double, minutes: Double)? {
            guard let book = model.orderBook.latest, let bid = book.bids.first, let ask = book.asks.first,
                  let candle = model.candles.last else { return nil }
            return ((bid.price + ask.price) / 2 - candle.close, book.time.timeIntervalSince(candle.openTime) / 60)
        }
        await wait { model.candleCount > 100 && gap().map { abs($0.minutes) <= interval.seconds / 60 + 2 } == true }
        try await Task.sleep(for: .seconds(1.5))
        let (price, minutes) = try #require(gap())
        #expect(abs(price) < 150 && minutes >= -1 && minutes <= interval.seconds / 60 + 1, "\(price) \(minutes)")

        let renderer = DepthChartRenderer()
        renderer.book = model.orderBook.latest
        #expect(renderer.snapshot(width: 800, height: 400) != nil)
    }

    @Test func reconnectsAfterAnErrorAndStopsForAnotherMarket() async throws {
        let model = OrderBookModel()
        model.restart(source: FailingBookSource(), symbol: MarketSymbol("X"), interval: .m1, isLive: true)
        await wait { model.latest != nil }
        #expect(model.latest?.bids.first?.price == 99)
        try await Task.sleep(for: .seconds(2.6)) // the first retry waits two seconds
        #expect(model.history.count >= 1)
        model.restart(source: ReplaySource(recordings: [:]), symbol: MarketSymbol("Y"), interval: .m1, isLive: false)
        #expect(model.latest == nil)
    }

    @Test func launchArgumentAndLook() {
        #expect(!LookModel(launch: LaunchOptions(arguments: [])).showsDepth)
        let look = LookModel(launch: LaunchOptions(arguments: ["--depth"]))
        #expect(look.showsDepth)
        #expect(DepthPane.effects(for: look) == .depth)
        look.apply(.neon)
        #expect(DepthPane.effects(for: look) == ChartPreset.neon.effects.adding(DemoShaders.manifests))
    }
}
