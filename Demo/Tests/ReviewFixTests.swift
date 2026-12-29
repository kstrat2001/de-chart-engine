import DEChartEngine
import DEMarketData
import Foundation
import Testing
@testable import DEChart

/// A source whose symbol list and candle stream are driven by the test.
private final class FakeSource: MarketDataSource, @unchecked Sendable {
    let name: String
    let symbolsDelay: Duration
    let symbolList: [MarketSymbol]
    let candlesToSend: [Candle]
    let failAfter: Bool

    init(name: String, symbolsDelay: Duration = .zero, symbols: [MarketSymbol], candles: [Candle] = [], failAfter: Bool = false) {
        self.name = name
        self.symbolsDelay = symbolsDelay
        self.symbolList = symbols
        self.candlesToSend = candles
        self.failAfter = failAfter
    }

    func symbols() async throws -> [MarketSymbol] {
        if symbolsDelay > .zero { try await Task.sleep(for: symbolsDelay) }
        return symbolList
    }

    func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> {
        let candles = candlesToSend, fail = failAfter
        return AsyncThrowingStream { continuation in
            for c in candles { continuation.yield(c) }
            if fail { continuation.finish(throwing: URLError(.notConnectedToInternet)) }
        }
    }
    func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error> { AsyncThrowingStream { $0.finish() } }
    func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> { AsyncThrowingStream { $0.finish() } }
}

private let t0 = Date(timeIntervalSince1970: 1_767_225_600)
private func candle(_ i: Int, close: Double = 100) -> Candle {
    let open = t0.addingTimeInterval(Double(i) * 60)
    return Candle(openTime: open, closeTime: open.addingTimeInterval(59.999), open: 100, high: max(100, close), low: min(100, close), close: close, volume: 1)
}

@MainActor
@Suite struct ChartModelTests {
    private func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    /// Waits for a result instead of a time: a busy machine may need much longer than an idle one.
    private func wait(until done: () -> Bool) async {
        for _ in 0..<1_000 where !done() { await wait(10) }
    }

    @Test func lateSymbolListFromThePreviousSourceIsIgnored() async {
        let live = FakeSource(name: "live", symbolsDelay: .milliseconds(300), symbols: [MarketSymbol("ETH"), MarketSymbol("SOL")])
        let replay = FakeSource(name: "replay", symbols: [MarketSymbol("BTC")])
        let model = ChartModel(sourceKind: .live, makeSource: { $0 == .live ? live : replay })
        model.start()
        model.sourceKind = .replay
        await wait(700)
        #expect(model.symbols == [MarketSymbol("BTC")])
        #expect(model.symbol == MarketSymbol("BTC"))
    }

    @Test func cancelledStreamDoesNotOverwriteStatus() async {
        let failing = FakeSource(name: "live", symbols: [MarketSymbol("BTC")], candles: [candle(0)], failAfter: true)
        let replay = FakeSource(name: "replay", symbols: [MarketSymbol("BTC")], candles: (0..<5).map { candle($0) })
        let model = ChartModel(sourceKind: .live, makeSource: { $0 == .live ? failing : replay })
        model.start()
        model.sourceKind = .replay
        await wait(1500)
        #expect(!model.status.hasPrefix("Disconnected"), "status was (model.status)")
        #expect(model.candles.count == 5)
    }

    @Test func candleBufferUpdatesIncrementallyAndRespectsCap() async {
        let data = (0..<5_050).map { candle($0, close: 100 + Double($0)) }
        let source = FakeSource(name: "replay", symbols: [MarketSymbol("BTC")], candles: data)
        let model = ChartModel(sourceKind: .replay, makeSource: { _ in source })
        model.start()
        await wait { model.lastPrice == 5_149.0 }
        #expect(model.candleCount == 5_000)
        #expect(model.candleBuffer.count == 5_000)
        #expect(model.candleVersion > 0)
        #expect(model.lastPrice == 5_149.0)
        #expect(model.candleBuffer.first?.close == 150.0)
        #expect(model.candleBuffer.last?.close == 5_149.0)
    }

    @Test func mergesUpdatesAndOutOfOrderCandles() async {
        let data = [candle(0), candle(1), candle(2), candle(1, close: 111), candle(3), candle(3, close: 90)]
        let source = FakeSource(name: "replay", symbols: [MarketSymbol("BTC")], candles: data)
        let model = ChartModel(sourceKind: .replay, makeSource: { _ in source })
        model.start()
        await wait { model.chartCandles.last?.close == 90 }
        #expect(model.candles.map(\.openTime) == (0..<4).map { candle($0).openTime })
        #expect(model.candles[1].close == 111)
        #expect(model.candles[3].close == 90)
        #expect(model.chartCandles.count == 4)
        #expect(model.chartCandles[1].close == 111)
    }

    @Test func restartResetsPublishedCandles() async {
        let source = FakeSource(name: "replay", symbols: [MarketSymbol("BTC")], candles: (0..<5).map { candle($0) })
        let model = ChartModel(sourceKind: .replay, makeSource: { _ in source })
        model.start()
        await wait { model.chartCandles.count == 5 }
        #expect(model.candles.count == 5)
        model.restart()
        #expect(model.chartCandles.isEmpty)
        await wait { model.chartCandles.count == 5 }
        #expect(model.candles.count == 5)
        #expect(model.chartCandles.count == 5)
    }
}

@MainActor
@Suite struct LookModelTests {
    private func look() -> LookModel { LookModel(launch: LaunchOptions(arguments: [])) }

    @Test func loadingAPresetNamedLikeABuiltInKeepsIDsUnique() {
        let look = look()
        var custom = ChartPreset.neon
        custom.name = "Classic"
        look.load(custom)
        let ids = look.allPresets.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(look.allPresets.count == DemoShaders.allPresets.count)
        look.load(ChartPreset(name: "Mine", series: .line, effects: .standard))
        #expect(look.allPresets.count == DemoShaders.allPresets.count + 1)
        look.load(ChartPreset(name: "Mine", series: .candles, effects: .standard))
        #expect(look.allPresets.count == DemoShaders.allPresets.count + 1)
    }

    @Test func editedClearsThePresetName() {
        let look = look()
        look.apply(.neon)
        #expect(look.presetName == "Neon")
        look.edited()
        #expect(look.presetName == nil)
    }
}

@MainActor
@Suite struct ReviewLaunchTests {
    @Test func renderShowcaseImpliesReplay() {
        #expect(LaunchOptions(arguments: ["--render-showcase", "/tmp/x"]).source == .replay)
    }

    @Test func windowSizeMustBePositiveAndFinite() {
        #expect(LaunchOptions(arguments: ["--window", "0x720"]).windowSize == nil)
        #expect(LaunchOptions(arguments: ["--window", "-5x720"]).windowSize == nil)
        #expect(LaunchOptions(arguments: ["--window", "infx720"]).windowSize == nil)
        #expect(LaunchOptions(arguments: ["--window", "1280x720"]).windowSize == CGSize(width: 1280, height: 720))
    }
}

@MainActor
@Suite struct ShowcaseWrapTests {
    @Test func firstPassStartsFromTheFirstStep() {
        let look = LookModel(launch: LaunchOptions(arguments: []))
        Showcase.apply(at: 0, to: look)
        // An effect that is off on both sides of the blend keeps its strength, so switching it on later shows it.
        #expect(!look.effects.isEnabled("glow"))
        #expect(look.effects.float("glow", "intensity") == Showcase.steps[0].look.float("glow", "intensity"))
        #expect(!look.effects.isEnabled("grid"))
        for id in ["line", "glow", "grid", "live"] { #expect(look.effects.isEnabled(id) == Showcase.steps[0].look.isEnabled(id)) }
        #expect(look.series == Showcase.steps[0].series)
    }
}
