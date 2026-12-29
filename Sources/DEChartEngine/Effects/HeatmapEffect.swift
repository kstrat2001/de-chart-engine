import Foundation
import simd

extension EffectLibrary {
    /// Resting order book size over time and price, drawn behind the grid and the series.
    /// Needs an `OrderBookHistory` (see `ChartView.orderBook(_:)`); without one it draws nothing.
    public static let heatmap = EffectManifest(
        id: "heatmap",
        name: "Order book heatmap",
        summary: "Resting order book size over time and price, behind the candles. Shows nothing until the chart is given an order book.",
        enabledByDefault: false,
        strengthKey: "opacity",
        parameters: [
            .float("opacity", "Opacity", default: 0.9, range: 0...1, help: "Opacity of the largest resting sizes."),
            .float("intensity", "Intensity", default: 1, range: 0.25...4, help: "Gain. Higher values bring out smaller orders."),
            .float("contrast", "Contrast", default: 2.3, range: 0.5...5, help: "Higher values dim ordinary sizes and leave the walls."),
            .color("bidColor", "Bids", default: [0.10, 0.46, 1.0, 1], help: "Color of resting buy orders."),
            .color("askColor", "Asks", default: [0.66, 0.27, 1.0, 1], help: "Color of resting sell orders."),
            .color("wallColor", "Walls", default: [1.0, 0.88, 0.58, 1], help: "Color the largest sizes shade toward."),
        ])
}
