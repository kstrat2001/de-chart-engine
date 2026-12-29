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
    @Test func theReplaysBookReachesTheChart() async throws {
        let btc = MarketSymbol("BTC")
        var books: [OrderBookSnapshot] = []
        await DepthPane.follow(ReplaySource.synthetic(count: 5), btc) { books.append($0) }
        #expect(books.count == 5)
        let last = try #require(books.last)
        #expect(last.bids.count == 60 && last.asks.count == 60)

        let renderer = DepthChartRenderer()
        renderer.book = last
        #expect(renderer.snapshot(width: 800, height: 400) != nil)
    }

    @Test func reconnectsAfterAnErrorAndStopsWhenCanceled() async throws {
        let count = Counter()
        let task = Task { await DepthPane.follow(FailingBookSource(), MarketSymbol("X")) { _ in count.value += 1 } }
        try await Task.sleep(for: .seconds(2.6)) // the first retry waits two seconds
        #expect(count.value == 2)
        task.cancel()
        await task.value
    }

    private final class Counter { var value = 0 }

    @Test func launchArgumentAndLook() {
        #expect(!LookModel(launch: LaunchOptions(arguments: [])).showsDepth)
        let look = LookModel(launch: LaunchOptions(arguments: ["--depth"]))
        #expect(look.showsDepth)
        #expect(DepthPane.effects(for: look) == .depth)
        look.apply(.neon)
        #expect(DepthPane.effects(for: look) == ChartPreset.neon.effects.adding(DemoShaders.manifests))
    }
}
