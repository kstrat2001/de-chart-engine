import Foundation
import Testing
@testable import DEChartEngine

@Suite struct ChartViewportTests {
    @Test func followsLatestByDefault() {
        let vp = ChartViewport(visibleCount: 100)
        let range = vp.visibleRange(candleCount: 500)
        #expect(range.hi == 500 + ChartViewport.rightPadding)
        #expect(range.hi - range.lo == 100)
    }

    @Test func panBackAndForwardReturnsToFollowing() {
        var vp = ChartViewport(visibleCount: 100)
        vp.pan(byCandles: 50, candleCount: 500)
        #expect(!vp.isFollowingLatest)
        vp.pan(byCandles: -80, candleCount: 500)
        #expect(vp.isFollowingLatest)
    }

    @Test func zoomIsClamped() {
        var vp = ChartViewport(visibleCount: 100)
        vp.zoom(by: 1000)
        #expect(vp.visibleCount == ChartViewport.minVisible)
        vp.zoom(by: 0.00001)
        #expect(vp.visibleCount == ChartViewport.maxVisible)
    }

    @Test func priceRangeCoversVisibleCandles() throws {
        let candles = (0..<10).map { i in
            ChartCandle(time: Date(timeIntervalSince1970: Double(i) * 60), open: 100, high: 100 + Double(i), low: 99 - Double(i), close: 100)
        }
        let range = try #require(ChartViewport.priceRange(of: candles, lo: 5, hi: 8, padding: 0))
        #expect(range.min == 99 - 7)
        #expect(range.max == 100 + 7)
    }
}
