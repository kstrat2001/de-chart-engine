import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import DEChartEngine

@Suite("Duplicate price-line IDs")
@MainActor
struct DuplicatePriceLineIDTests {
    private func candles() -> [ChartCandle] {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        return (0..<60).map { i in
            let base = 100 + Double(i % 7)
            return ChartCandle(time: start.addingTimeInterval(Double(i) * 60), open: base, high: base + 3, low: base - 3, close: base + 1, volume: 10)
        }
    }

    @Test("chart renders two price lines that share an ID")
    func duplicateIDsRender() {
        let green = SIMD4<Float>(0.15, 0.78, 0.52, 0.9)
        let amber = SIMD4<Float>(0.95, 0.65, 0.15, 0.9)
        let lines = [
            ChartPriceLine(id: "dup", price: 101, color: green, tag: "BUY 1.00", priceLabel: "101"),
            ChartPriceLine(id: "dup", price: 101.2, color: amber, tag: "SELL 2.00", priceLabel: "101.2"),
            ChartPriceLine(id: "dup", price: 103, color: green, tag: "TP 0.50", priceLabel: "103"),
        ]
        let view = ChartView(
            candles: candles(),
            priceLines: lines
        ).frame(width: 480, height: 320)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        #expect(renderer.cgImage != nil)
    }

    @Test("axis placement keeps both pills when IDs repeat")
    func placeAvoidingKeepsDuplicateIDs() {
        typealias Item = PriceLineLabelLayout.Item
        let items = [Item(id: "dup", anchorY: 100, height: 16), Item(id: "dup", anchorY: 102, height: 16)]
        let placed = PriceLineLabelLayout.placeAvoiding(items, obstacles: [], gap: 3, bounds: 0...400)
        #expect(placed.count == 2)
        let ys = placed.map(\.centerY).sorted()
        #expect(ys[1] - ys[0] >= 19 - 1e-9)
    }
}
