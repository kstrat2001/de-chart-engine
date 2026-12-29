import DEChartEngine
import DEMarketData
import Foundation
import Observation

/// Records the source's order book for the heatmap, from the moment the chart opens or switches markets.
/// Live feeds have no book history, so the heatmap starts empty and grows; replays bring books for their history.
@Observable
@MainActor
final class OrderBookModel {
    /// Shared with the chart by reference, so new snapshots need no view update.
    @ObservationIgnored let history = OrderBookHistory()
    /// When the first live snapshot arrived. `nil` for replays and while waiting.
    private(set) var recordingSince: Date?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The live market being recorded.
    @ObservationIgnored private var liveSymbol: MarketSymbol?

    deinit { task?.cancel() }

    func restart(source: any MarketDataSource, symbol: MarketSymbol, isLive: Bool) {
        // Another candle interval shows the same book, and what was recorded live can't be loaded again.
        if isLive, liveSymbol == symbol { return }
        liveSymbol = isLive ? symbol : nil
        let previous = task
        previous?.cancel()
        recordingSince = nil
        let history = history
        task = Task.detached(priority: .utility) { [weak self] in
            // The previous stream must have stopped appending before its market is cleared.
            await previous?.value
            guard !Task.isCancelled else { return }
            history.removeAll()
            var announced = !isLive
            var attempt = 0
            while !Task.isCancelled {
                do {
                    for try await book in source.book(symbol) {
                        if Task.isCancelled { return }
                        history.append(OrderBookSnapshot(book))
                        attempt = 0
                        if !announced {
                            announced = true
                            await self?.started(at: book.time)
                        }
                    }
                    return
                } catch {
                    // The chart works without its book, so a failure retries quietly; the pause stays empty in the heatmap.
                }
                attempt += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
            }
        }
    }

    private func started(at time: Date) {
        if !Task.isCancelled { recordingSince = time }
    }

    /// Says why a live heatmap doesn't reach back in time.
    func note(isLive: Bool) -> String {
        guard isLive else { return "Synthetic order book" }
        guard let recordingSince else { return "Waiting for the order book" }
        return "Order book recorded since \(recordingSince.formatted(date: .omitted, time: .shortened)). The feed has no history."
    }
}

extension OrderBookSnapshot {
    init(_ book: BookUpdate) {
        self.init(time: book.time, bids: book.bids.map { OrderBookLevel(price: $0.price, size: $0.size) },
                  asks: book.asks.map { OrderBookLevel(price: $0.price, size: $0.size) })
    }
}
