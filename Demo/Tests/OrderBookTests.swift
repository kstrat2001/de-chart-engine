import CoreGraphics
import DEChartEngine
import DEMarketData
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DEChart

@MainActor
@Suite struct OrderBookTests {
    /// Waits for a condition instead of a fixed time.
    private func wait(upTo seconds: Double = 20, until done: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Emits one book per call, priced by symbol, and never ends.
    private struct BookSource: MarketDataSource {
        func symbols() async throws -> [MarketSymbol] { [MarketSymbol("BTC"), MarketSymbol("ETH")] }
        func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> { AsyncThrowingStream { _ in } }
        func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error> { AsyncThrowingStream { _ in } }
        func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> {
            let price = symbol.id == "BTC" ? 48_000.0 : 2_000
            return AsyncThrowingStream { continuation in
                for i in 0..<3 {
                    continuation.yield(BookUpdate(time: Date(timeIntervalSince1970: 1_767_225_600 + Double(i)),
                                                  bids: [BookLevel(price: price - 10, size: 5, orders: 1)], asks: [BookLevel(price: price + 10, size: 5, orders: 1)]))
                }
            }
        }
    }

    @Test func recordsTheBookAndStartsOverForAnotherMarket() async throws {
        let model = ChartModel(sourceKind: .live, makeSource: { _ in BookSource() })
        #expect(model.orderBook.note(isLive: true) == "Waiting for the order book")
        model.start()
        let time = Date(timeIntervalSince1970: 1_767_225_601)
        await wait { model.orderBook.history.count == 3 && model.orderBook.recordingSince != nil }
        #expect(model.orderBook.history.restingSize(at: time, price: 47_990)?.side == .bid)
        #expect(model.orderBook.note(isLive: true).contains("The feed has no history"))
        // The book doesn't depend on the candle interval, and what was recorded can't be loaded again.
        model.interval = .m5
        #expect(model.orderBook.recordingSince != nil && model.orderBook.history.count == 3)
        model.symbol = MarketSymbol("ETH")
        await wait { model.orderBook.history.restingSize(at: time, price: 2_010) != nil }
        #expect(model.orderBook.history.restingSize(at: time, price: 2_010)?.side == .ask)
        #expect(model.orderBook.history.restingSize(at: time, price: 47_990) == nil)
        #expect(model.orderBook.history.count == 3)
    }

    /// The replay as the app plays it: history arrives with its books, and the heatmap draws behind the candles.
    @Test func replayFillsTheHeatmap() async throws {
        let model = ChartModel(sourceKind: .replay, makeSource: AppEnvironment.makeSource)
        model.start()
        await wait { model.candleCount >= 500 && model.orderBook.history.count >= 5_000 }
        #expect(model.orderBook.note(isLive: false) == "Synthetic order book")
        let candle = try #require(model.candles.dropFirst(300).first)
        let book = model.orderBook.history
        #expect(book.restingSize(at: candle.openTime.addingTimeInterval(1), price: candle.open + 200)?.side == .ask)
        #expect(book.restingSize(at: candle.openTime.addingTimeInterval(1), price: candle.open - 200)?.side == .bid)

        let look = LookModel(launch: LaunchOptions(arguments: ["--heatmap"]))
        #expect(look.effects.isEnabled("heatmap"))
        let renderer = ChartRenderer()
        renderer.candles = model.chartCandles
        renderer.effects = look.effects
        renderer.viewport = ChartViewport(visibleCount: 130)
        let plain = try #require(renderer.snapshot(width: 2400, height: 1200)?.dataProvider?.data as Data?)
        renderer.orderBook = book
        let image = try #require(renderer.snapshot(width: 2400, height: 1200))
        #expect(image.dataProvider?.data as Data? != plain)
        // PNGs to look at: TEST_RUNNER_DECHART_RENDER_DIR=<dir> xcodebuild ... test
        if let directory = ProcessInfo.processInfo.environment["DECHART_RENDER_DIR"] {
            for (name, visible, right) in [("demo", 130.0, nil), ("demo-close", 40, nil), ("demo-far", 500, nil), ("demo-back", 150, 330)] as [(String, Double, Double?)] {
                renderer.viewport = ChartViewport(visibleCount: visible, rightEdge: right)
                let image = try #require(renderer.snapshot(width: 2400, height: 1200))
                let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
                let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(destination, image, nil)
                #expect(CGImageDestinationFinalize(destination))
            }
        }
    }
}
