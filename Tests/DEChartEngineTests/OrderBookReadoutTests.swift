import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import DEChartEngine

@MainActor @Suite struct OrderBookReadoutTests {
    private let candles = HeatmapRenderTests.candles(20, missing: 5..<10)
    private let size = CGSize(width: 800, height: 400)

    private func probe(_ x: Double, _ y: Double, _ history: OrderBookHistory, viewport: ChartViewport? = nil) -> OrderBookHistory.RestingSize? {
        OrderBookProbe.resting(at: CGPoint(x: x, y: y), size: size, history: history, candles: candles,
                               viewport: viewport ?? ChartViewport(visibleCount: 20, rightEdge: 20), sampleCount: candles.count, priceRange: (80, 120))
    }

    @Test func mapsAxisPositionsToTimes() throws {
        #expect(OrderBookProbe.time(at: 2.5, candles: candles) == bookStart.addingTimeInterval(150))
        // The slot before the missing candles still lasts one minute, and the next slot starts at minute 10.
        #expect(OrderBookProbe.time(at: 4.5, candles: candles) == bookStart.addingTimeInterval(270))
        #expect(OrderBookProbe.time(at: 5.25, candles: candles) == bookStart.addingTimeInterval(615))
        #expect(OrderBookProbe.time(at: -0.1, candles: candles) == nil && OrderBookProbe.time(at: 15, candles: candles) == nil)
        #expect(OrderBookProbe.time(at: .nan, candles: candles) == nil && OrderBookProbe.time(at: 0, candles: []) == nil)
    }

    /// The readout must agree with the pixels: probe a wall inside its slot, beside it, and on the empty side of a gap.
    @Test func readsTheSizeUnderThePointer() throws {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<48 { history.append(makeBook(at: Double(i) * 15, levels: 15, walls: (41..<43).contains(i) ? [90: 250] : [:])) }
        // 10:15 to 10:45 is the second quarter to the third of slot 5: x 210 to 230. Price 90 is at y 300.
        let wall = try #require(probe(220, 300, history))
        #expect(abs(wall.size - 250) < 1 && wall.side == .bid && wall.price == 90)
        #expect(OrderBookReadout.text(wall, span: 40) == "\(ChartCrosshair.formatVolume(wall.size)) bid resting at 90")
        #expect(abs(try #require(probe(205, 300, history)).size - 1) < 0.01)
        #expect(try #require(probe(220, 100, history)).side == .ask)
        #expect(probe(700, 300, history) == nil) // no candle there
        #expect(probe(220, 398, history) == nil) // below the book
        #expect(probe(220, 300, OrderBookHistory()) == nil)
        // Zoomed out, a point covers several snapshots and reports the largest, like the pixel does.
        let far = ChartViewport(visibleCount: 400, rightEdge: 400)
        #expect(try #require(probe(10.4, 300, history, viewport: far)).size > 200)
        // The same on the price axis: a point covers 10 prices here, and the pointer sits 4 beside the wall.
        let coarse = OrderBookProbe.resting(at: CGPoint(x: 220, y: 390.6), size: size, history: history, candles: candles,
                                            viewport: ChartViewport(visibleCount: 20, rightEdge: 20), sampleCount: candles.count, priceRange: (0, 4_000))
        #expect(try #require(coarse).price == 90)
    }

    @Test func summarizesTheNewestBookForVoiceOver() {
        let history = OrderBookHistory(bucketSize: 1)
        #expect(OrderBookReadout.summary(of: history) == "No orders recorded")
        history.append(makeBook(at: 0, walls: [95: 40, 110: 80]))
        let text = OrderBookReadout.summary(of: history)
        #expect(text.contains("largest bid 40.0 at 95") && text.contains("largest ask 80.0 at 110"), "\(text)")
    }

    @Test func theModifierHandsTheHistoryToTheRenderer() {
        let history = OrderBookHistory()
        let chart = ChartView(candles: candles).orderBook(history)
        #expect(chart.orderBookHistory === history)
        let renderer = ChartRenderer()
        var content = ChartContent(candles: candles, lineValues: nil, series: .candles, effects: .standard, style: ChartStyle())
        content.orderBook = history
        content.apply(to: renderer, viewport: ChartViewport())
        #expect(renderer.orderBook === history)
        content.orderBook = nil
        content.apply(to: renderer, viewport: ChartViewport())
        #expect(renderer.orderBook == nil)
    }
}
