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

    /// In playback the whole recording's book is there, inside the budget, and the chart shows it up to the playhead.
    @Test func playbackShowsTheRecordingsBookUpToThePlayhead() async throws {
        let replay = try #require(AppEnvironment.makeSource(.replay) as? ReplaySource), btc = MarketSymbol("BTC")
        let candles = try #require(replay.recordings[btc]).candles
        let book = PlaybackBook()
        book.fill(from: replay, symbol: btc)
        await book.task?.value
        let history = try #require(book.history), range = try #require(history.timeRange)
        #expect(history.count == 40_000 && history.byteCount <= history.memoryBudget, "\(history.count) in \(history.byteCount)")
        #expect(range.lowerBound == candles[0].openTime && range.upperBound >= candles[19_999].openTime)
        // Another interval or a look at the settings keeps it; another market doesn't, and live data has none.
        book.fill(from: replay, symbol: btc)
        #expect(book.history === history)
        book.fill(from: replay, symbol: MarketSymbol("ETH"))
        #expect(book.history !== history && book.history != nil)
        book.clear()
        #expect(book.history == nil)
        book.fill(from: ReplaySource.synthetic(count: 10), symbol: btc)
        #expect(book.history == nil)

        let playback = ChartPlayback(candles: candles.map(\.chartCandle), leadIn: 140)
        let renderer = ChartRenderer()
        renderer.candleBuffer = playback.candleBuffer
        renderer.effects = LookModel(launch: LaunchOptions(arguments: ["--heatmap"])).effects
        renderer.orderBook = history
        for position in [150.0, 9_000.3, 19_990] {
            playback.seek(to: try #require(playback.history.first).time.addingTimeInterval(position * 60))
            renderer.notifyCandleBufferChanged()
            renderer.viewport = ChartViewport(visibleCount: 130, rightEdge: playback.position + 12)
            let image = try #require(renderer.snapshot(width: 2400, height: 1200))
            if let directory = ProcessInfo.processInfo.environment["DECHART_RENDER_DIR"] { try write(image, to: directory, "playback-\(Int(position))") }
        }
    }

    private func write(_ image: CGImage, to directory: String, _ name: String) throws {
        let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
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
                try write(image, to: directory, name)
            }
        }
    }
}
