import DEChartEngine
import DEMarketData
import Foundation
import Observation

@Observable
@MainActor
final class ChartModel {
    let source: any MarketDataSource
    var symbols: [MarketSymbol] = [MarketSymbol("BTC")]
    var symbol = MarketSymbol("BTC") {
        didSet { if symbol != oldValue { restart() } }
    }
    var interval: Interval = .m1 {
        didSet { if interval != oldValue { restart() } }
    }
    private(set) var candles: [Candle] = []
    /// Working copy that absorbs bursts (the history snapshot arrives as hundreds of yields);
    /// `candles` is published from it at most every 50 ms so SwiftUI doesn't re-render per candle.
    @ObservationIgnored private var working: [Candle] = []
    @ObservationIgnored private var publishScheduled = false
    private(set) var status = "Idle"

    private static let maxCandles = 5_000
    private var streamTask: Task<Void, Never>?
    private var started = false

    init(source: any MarketDataSource) {
        self.source = source
    }

    var lastPrice: Double? { candles.last?.close }

    var chartCandles: [ChartCandle] {
        candles.map { ChartCandle(time: $0.openTime, open: $0.open, high: $0.high, low: $0.low, close: $0.close, volume: $0.volume) }
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            if let list = try? await source.symbols(), !list.isEmpty {
                symbols = list
                if !list.contains(symbol) { symbol = list[0] }
            }
        }
        restart()
    }

    private func restart() {
        streamTask?.cancel()
        candles = []
        working = []
        let source = source
        let symbol = symbol
        let interval = interval
        streamTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                self?.status = "Connecting…"
                do {
                    for try await candle in source.candles(symbol, interval: interval) {
                        guard let self else { return }
                        self.merge(candle)
                        self.schedulePublish()
                        if self.status != "Live" { self.status = "Live" }
                        attempt = 0
                    }
                    if Task.isCancelled { return }
                    self?.status = "Stream ended"
                } catch {
                    self?.status = "Disconnected: \(error.localizedDescription)"
                }
                // Simple reconnect with capped backoff.
                attempt += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
            }
        }
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            self.publishScheduled = false
            self.candles = self.working
        }
    }

    private func merge(_ candle: Candle) {
        if let last = working.last {
            if candle.openTime == last.openTime {
                working[working.count - 1] = candle
                return
            }
            if candle.openTime < last.openTime {
                if let i = working.lastIndex(where: { $0.openTime <= candle.openTime }) {
                    if working[i].openTime == candle.openTime { working[i] = candle } else { working.insert(candle, at: i + 1) }
                } else {
                    working.insert(candle, at: 0)
                }
                return
            }
        }
        working.append(candle)
        if working.count > Self.maxCandles { working.removeFirst(working.count - Self.maxCandles) }
    }
}
