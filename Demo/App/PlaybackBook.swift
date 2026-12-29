import DEChartEngine
import DEMarketData
import SwiftUI

/// The order book of a whole replay recording, for the heatmap in playback. The chart shows it up to the playhead.
/// It is there again at once after a seek, so it is recorded ahead, in the background.
@Observable
@MainActor
final class PlaybackBook {
    private struct Key: Equatable {
        var symbol: MarketSymbol
        var candles: Int
    }

    /// Nil without a recording, for example with live data.
    private(set) var history: OrderBookHistory?
    @ObservationIgnored private var key: Key?
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    deinit { task?.cancel() }

    /// Starts recording, unless this market's book is there already.
    func fill(from replay: ReplaySource, symbol: MarketSymbol) {
        let recording = replay.recordings[symbol] ?? .init()
        let new = Key(symbol: symbol, candles: recording.candles.count)
        guard new != key else { return }
        clear()
        guard !recording.books.isEmpty || replay.booksPerCandle > 0 && !recording.candles.isEmpty else { return }
        key = new
        let history = OrderBookHistory()
        self.history = history
        task = Task.detached(priority: .utility) {
            let levels = replay.recordedBooks(symbol).first { _ in true }.map { $0.bids.count + $0.asks.count } ?? 0
            let limit = Self.limit(levels: levels, budget: history.memoryBudget)
            for book in replay.recordedBooks(symbol, limit: limit) {
                if Task.isCancelled { return }
                history.append(OrderBookSnapshot(book))
            }
        }
    }

    func clear() {
        task?.cancel()
        task = nil
        key = nil
        history = nil
    }

    /// Books that surely fit. A level takes about 6.5 bytes. A longer recording is thinned evenly, because dropping its
    /// oldest books would leave the start of the playback empty.
    nonisolated static func limit(levels: Int, budget: Int) -> Int { budget / (max(levels, 1) * 8) }
}

extension ChartView {
    /// Shows a replay's order book behind the played candles while the heatmap is on.
    func playedBook(_ book: PlaybackBook, model: ChartModel, look: LookModel) -> some View {
        let isOn = look.effects.isEnabled("heatmap")
        return orderBook(book.history)
            .overlay(alignment: .bottomLeading) {
                if isOn, book.history != nil, !look.cleanCapture {
                    Text(model.orderBook.note(isLive: false))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 12)
                        .padding(.bottom, 26) // above the time labels
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: [isOn.description, model.sourceKind.rawValue, model.symbol.id], initial: true) {
                if let replay = model.source as? ReplaySource {
                    if isOn { book.fill(from: replay, symbol: model.symbol) }
                } else {
                    book.clear()
                }
            }
    }
}
