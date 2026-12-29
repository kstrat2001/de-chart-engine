import DEChartEngine
import DEMarketData
import Foundation
import Testing
@testable import DEChart

@MainActor
@Suite struct DemoPlaybackTests {
    private func look() -> LookModel { LookModel(launch: LaunchOptions(arguments: [])) }

    @Test func parsesThePlaybackSpeed() {
        #expect(LaunchOptions(arguments: ["--playback-speed", "600"]).playbackSpeed == 600)
        #expect(LaunchOptions(arguments: ["--playback-speed", "0.25"]).playbackSpeed == 0.25)
        for bad in ["0", "-2", "inf", "nan", "fast"] { #expect(LaunchOptions(arguments: ["--playback-speed", bad]).playbackSpeed == nil) }
        #expect(LaunchOptions(arguments: []).playbackSpeed == nil)
    }

    @Test func playsTheWholeRecordingAndFollowsTheInterval() {
        let model = ChartModel(sourceKind: .replay, makeSource: { _ in ReplaySource.synthetic(count: 3_000, seed: 7) })
        let demo = DemoPlayback(), look = look()
        look.viewport.rightEdge = 60
        demo.setActive(true, model: model, look: look, speed: 600)
        #expect(demo.isActive && demo.playback.isPlaying && demo.playback.speed == 600)
        #expect(demo.playback.history.count == 3_000 && demo.playback.position == 140)
        #expect(look.viewport.isFollowingLatest)

        model.interval = .m15
        demo.reload(from: model)
        #expect(demo.playback.history.count == 200 && demo.playback.interval == 900)
        #expect(demo.playback.candlesPerSecond == 10 && demo.playback.isPlaying)   // the same pace
        // The recording's own minutes shape the candle: after 5 of them it is exactly those 5.
        let minutes = (model.source as! ReplaySource).recordings[model.symbol]!.candles[1_500..<1_505]
        demo.playback.seek(to: minutes.last!.openTime.addingTimeInterval(60))
        let shown = demo.playback.candleBuffer.last!
        #expect(abs(shown.close - minutes.last!.close) < 1e-6)
        #expect(abs(shown.high - minutes.map(\.high).max()!) < 1e-6)

        demo.setActive(false, model: model, look: look)
        #expect(!demo.playback.isPlaying && demo.playback.history.isEmpty)
    }

    @Test func aPausedPlaybackStaysPausedAcrossIntervals() {
        let model = ChartModel(sourceKind: .replay, makeSource: { _ in ReplaySource.synthetic(count: 600, seed: 7) })
        let demo = DemoPlayback(), look = look()
        demo.setActive(true, model: model, look: look)
        demo.playback.pause()
        model.interval = .m5
        demo.reload(from: model)
        #expect(!demo.playback.isPlaying && demo.playback.history.count == 120)
    }

    @Test func thePaceIsTheSameEveryTime() {
        let model = ChartModel(sourceKind: .replay, makeSource: { _ in ReplaySource.synthetic(count: 3_000, seed: 7) })
        let demo = DemoPlayback(), look = look()
        model.interval = .m15
        for _ in 0..<3 {
            demo.setActive(true, model: model, look: look)
            #expect(demo.playback.candlesPerSecond == 4)
            demo.setActive(false, model: model, look: look)
        }
    }

    /// A live source has no recording: playback takes what the model has loaded.
    @Test func waitsForLoadedHistory() async throws {
        let model = ChartModel(sourceKind: .live, makeSource: { _ in LoadedSource() })
        let demo = DemoPlayback()
        model.start()
        demo.setActive(true, model: model, look: look(), speed: 60)
        #expect(demo.playback.history.isEmpty)
        for _ in 0..<100 where demo.playback.history.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(demo.playback.history.count == 300 && demo.playback.isPlaying)
        demo.playback.pause()
    }
}

/// Delivers 300 candles as a live source does: history first, then nothing for a while.
private struct LoadedSource: MarketDataSource {
    private let replay = ReplaySource.synthetic(count: 300, seed: 3)
    func symbols() async throws -> [MarketSymbol] { try await replay.symbols() }
    func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> { replay.candles(symbol, interval: interval) }
    func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error> { replay.trades(symbol) }
    func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> { replay.book(symbol) }
}
