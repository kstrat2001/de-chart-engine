import DEChartEngine
import DEMarketData
import SwiftUI

extension OrderBookSnapshot {
    init(_ update: BookUpdate) {
        self.init(time: update.time,
                  bids: update.bids.map { OrderBookLevel(price: $0.price, size: $0.size) },
                  asks: update.asks.map { OrderBookLevel(price: $0.price, size: $0.size) })
    }
}

/// The order book under the chart. Subscribes only while it is shown, and is its own view so that books, which come
/// many times a second, re-evaluate nothing else.
struct DepthPane: View {
    let model: ChartModel
    let look: LookModel
    @State private var book: OrderBookSnapshot?
    @State private var visibleRange: Double?

    static let height: CGFloat = 230

    private struct Market: Hashable {
        var source: DataSourceKind
        var symbol: MarketSymbol
    }

    /// The panel's line, glow and grid settings; the plain Classic look keeps the depth chart's own.
    static func effects(for look: LookModel) -> ChartEffects {
        look.presetName == ChartPreset.classic.name ? .depth : look.effects
    }

    private var style: DepthChartStyle {
        var style = DepthChartStyle()
        style.showsLabels = !look.cleanCapture
        return style
    }

    var body: some View {
        DepthChartView(book: book, style: style, effects: Self.effects(for: look), visibleRange: $visibleRange)
            .frame(height: Self.height)
            .task(id: Market(source: model.sourceKind, symbol: model.symbol)) {
                visibleRange = nil
                await Self.follow(model.source, model.symbol) { book = $0 }
            }
    }

    /// Delivers books until the task is canceled, reconnecting after an error.
    static func follow(_ source: any MarketDataSource, _ symbol: MarketSymbol, onBook: (OrderBookSnapshot) -> Void) async {
        var failures = 0
        while !Task.isCancelled {
            do {
                for try await update in source.book(symbol) {
                    onBook(OrderBookSnapshot(update))
                    failures = 0
                }
                return
            } catch {
                failures += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(failures, 5))))
            }
        }
    }
}
