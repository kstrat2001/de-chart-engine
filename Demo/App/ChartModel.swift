import DEChartEngine
import DEMarketData
import Foundation
import Observation

/// Market data for the chart. The source is created by an injected factory, so views never know which exchange it is.
@Observable
@MainActor
final class ChartModel {
    var sourceKind: DataSourceKind {
        didSet { if sourceKind != oldValue { switchSource() } }
    }
    private(set) var source: any MarketDataSource
    var symbols: [MarketSymbol] = [MarketSymbol("BTC")]
    var symbol = MarketSymbol("BTC") {
        didSet { if symbol != oldValue { restart() } }
    }
    var interval: Interval = .m1 {
        didSet { if interval != oldValue { restart() } }
    }
    /// Reference-backed candle buffer updated incrementally (only the changed tail) so live ticks
    /// never trigger a 5,000-candle copy-on-write clone.
    @ObservationIgnored let candleBuffer = ChartCandleBuffer(maxCandles: ChartModel.maxCandles)
    let orderBook = OrderBookModel()
    /// Monotonically increasing revision published at most every 16 ms so ChartView updates without array copies.
    private(set) var candleVersion: UInt64 = 0
    private(set) var candleCount: Int = 0
    private(set) var lastPrice: Double? = nil
    private(set) var status = "Idle"

    /// Snapshot of raw candles (only materialized on demand, e.g. for snapshots/tests; live ticks never copy it).
    var candles: [Candle] { working }
    /// Snapshot of engine candles (only materialized on demand).
    var chartCandles: [ChartCandle] { candleBuffer.snapshot() }

    @ObservationIgnored private let makeSource: (DataSourceKind) -> any MarketDataSource
    /// Single-owner working array that absorbs bursts; never assigned out by value during live updates,
    /// keeping retain count == 1 so mutations happen strictly in place with zero copy-on-write copies.
    @ObservationIgnored private var working: [Candle] = []
    @ObservationIgnored private var publishScheduled = false
    @ObservationIgnored private var lastPublish = ContinuousClock.now
    /// Lowest index of `working` changed since the last publish.
    @ObservationIgnored private var dirtyFrom = 0
    private static let publishInterval = Duration.milliseconds(16)
    @ObservationIgnored private var generation = 0
    private static let maxCandles = 5_000
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var symbolsTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    /// Bumped on every source switch, so a symbol list from the previous source is ignored.
    @ObservationIgnored private var sourceGeneration = 0

    init(sourceKind: DataSourceKind, makeSource: @escaping (DataSourceKind) -> any MarketDataSource) {
        self.sourceKind = sourceKind
        self.makeSource = makeSource
        self.source = makeSource(sourceKind)
    }



    func start() {
        guard !started else { return }
        started = true
        loadSymbols()
        restart()
    }

    /// Restarts the stream from the beginning (replay data starts over, so takes are reproducible).
    func restart() {
        streamTask?.cancel()
        generation += 1
        let generation = generation
        working.removeAll(keepingCapacity: true)
        candleVersion = candleBuffer.removeAll()
        candleCount = 0
        lastPrice = nil
        dirtyFrom = 0
        publishScheduled = false
        let source = source
        let symbol = symbol
        let interval = interval
        orderBook.restart(source: source, symbol: symbol, interval: interval, isLive: sourceKind == .live)
        streamTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard self?.setStatus("Connecting…", generation: generation) == true else { return }
                do {
                    for try await candle in source.candles(symbol, interval: interval) {
                        guard let self, self.generation == generation, !Task.isCancelled else { return }
                        self.merge(candle)
                        self.schedulePublish()
                        if self.status != "Live" { self.status = "Live" }
                        attempt = 0
                    }
                    self?.setStatus("Stream ended", generation: generation)
                    return
                } catch {
                    if Task.isCancelled { return }
                    self?.setStatus("Disconnected: \(error.localizedDescription)", generation: generation)
                }
                // Simple reconnect with capped backoff.
                attempt += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
            }
        }
    }

    /// Sets the status only if this stream is still the current one, so a cancelled stream can't overwrite it.
    @discardableResult
    private func setStatus(_ text: String, generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        if status != text { status = text }
        return true
    }

    private func switchSource() {
        source = makeSource(sourceKind)
        loadSymbols()
        restart()
    }

    private func loadSymbols() {
        symbolsTask?.cancel()
        sourceGeneration += 1
        let token = sourceGeneration
        let source = source
        symbolsTask = Task { [weak self] in
            guard let list = try? await source.symbols(), !list.isEmpty, !Task.isCancelled,
                  let self, self.sourceGeneration == token else { return }
            symbols = list
            if !list.contains(symbol) { symbol = list[0] }
        }
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        let wait = max(.zero, Self.publishInterval - (ContinuousClock.now - lastPublish))
        Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            self?.publish()
        }
    }

    /// Publishes only the changed tail of `working` into `candleBuffer` at most once per frame.
    /// Because `working` is never shared out by value, subsequent merges mutate in place without copying up to 5,000 candles.
    private func publish() {
        guard publishScheduled else { return }
        publishScheduled = false
        lastPublish = .now
        let from = min(dirtyFrom, candleBuffer.count, working.count)
        dirtyFrom = working.count
        let tail = working[from...].lazy.map {
            ChartCandle(time: $0.openTime, open: $0.open, high: $0.high, low: $0.low, close: $0.close, volume: $0.volume)
        }
        candleVersion = candleBuffer.applyTail(from: from, candles: tail)
        candleCount = working.count
        lastPrice = working.last?.close
    }

    private func merge(_ candle: Candle) {
        if let last = working.last {
            if candle.openTime == last.openTime {
                working[working.count - 1] = candle
                dirtyFrom = min(dirtyFrom, working.count - 1)
                return
            }
            if candle.openTime < last.openTime {
                if let i = working.lastIndex(where: { $0.openTime <= candle.openTime }) {
                    if working[i].openTime == candle.openTime {
                        working[i] = candle
                        dirtyFrom = min(dirtyFrom, i)
                    } else {
                        working.insert(candle, at: i + 1)
                        dirtyFrom = min(dirtyFrom, i + 1)
                    }
                } else if working.count < Self.maxCandles {
                    working.insert(candle, at: 0)
                    dirtyFrom = 0
                } else {
                    return // older than everything kept; the history is capped
                }
                if working.count > Self.maxCandles {
                    working.removeFirst(working.count - Self.maxCandles)
                    dirtyFrom = 0
                }
                return
            }
        }
        working.append(candle)
        if working.count > Self.maxCandles {
            working.removeFirst(working.count - Self.maxCandles)
            dirtyFrom = 0
        }
    }
}
