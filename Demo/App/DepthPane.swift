import DEChartEngine
import DEMarketData
import SwiftUI

/// The order book under the chart. Its own view, so that books, which come many times a second, re-evaluate nothing else.
struct DepthPane: View {
    let model: ChartModel
    let look: LookModel
    @State private var visibleRange: Double?

    static let height: CGFloat = 230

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
        DepthChartView(book: model.orderBook.latest, style: style, effects: Self.effects(for: look), visibleRange: $visibleRange)
            .frame(height: Self.height)
            .onChange(of: [model.sourceKind.rawValue, model.symbol.id]) { visibleRange = nil }
    }
}
