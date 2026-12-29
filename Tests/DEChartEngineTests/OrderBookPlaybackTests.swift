import CoreGraphics
import Foundation
import Testing
@testable import DEChartEngine

/// The order book beside a playback: nothing after the playhead may be drawn or said.
@MainActor @Suite struct OrderBookPlaybackTests {
    private let hour = 3_600.0
    private func candles(_ n: Int = 30) -> [ChartCandle] {
        (0..<n).map { ChartCandle(time: bookStart.addingTimeInterval(Double($0) * hour), open: 100, high: 100.1, low: 99.9, close: 100, volume: 1) }
    }
    private func playback(hour position: Double) -> ChartPlayback {
        let p = ChartPlayback(candles: candles(), interval: hour, speed: 60, clock: ManualClock())
        p.seek(to: bookStart.addingTimeInterval(position * hour))
        return p
    }
    /// A book a minute for 30 hours. From hour 20.5 on, everything is 500 times as large.
    private func books() -> [OrderBookSnapshot] {
        var rng = BookGenerator(state: 8)
        return (0..<1_800).map { i in
            let future = i > 1_230 ? 500.0 : 1
            return makeBook(at: Double(i) * 60, levels: 15, size: Double.random(in: 1...6, using: &rng) * future, walls: [90: Double.random(in: 5...50, using: &rng) * future])
        }
    }
    private func history(_ books: [OrderBookSnapshot]) -> OrderBookHistory {
        let h = OrderBookHistory(bucketSize: 1)
        h.append(contentsOf: books)
        return h
    }
    private func draw(_ p: ChartPlayback, _ history: OrderBookHistory, visible: Double = 20, right: Double = 25) throws -> PixelGrid {
        let r = try HeatmapRenderTests.renderer([], history, visible: visible, right: right)
        r.candleBuffer = p.candleBuffer
        return try HeatmapRenderTests.draw(r)
    }

    /// The same pixels as with a history that ends at the playhead: same columns, same colors, nothing beyond it.
    @Test(arguments: [20.0, 20.171, 3.3, 0.4, 17.0667]) func looksLikeAHistoryThatEndsAtThePlayhead(at position: Double) throws {
        let p = playback(hour: position), all = books()
        let past = all.filter { $0.time <= p.currentTime! }
        for (visible, right) in [(20.0, 25.0), (60, 60)] {
            let shown = try draw(p, history(all), visible: visible, right: right), expected = try draw(p, history(past), visible: visible, right: right)
            // The shorter history holds its newest book a little longer than the playhead: compare up to there.
            let end = Int((position - (right - visible)) * 800 / visible)
            guard end > 2 else { continue }
            var different = 0
            for y in 0..<400 { for x in 0..<(end - 1) where shown.rgb(x, y) != expected.rgb(x, y) { different += 1 } }
            #expect(different == 0, "visible \(visible)")
            // The newest book is at least one pixel wide, however young it is.
            for y in [120, 300, 330] { #expect((shown.litColumns(row: y, over: 5).last ?? 0) <= end + 1, "visible \(visible), row \(y)") }
            #expect(shown.litColumns(row: 300, over: 5).count > end / 2)
        }
    }

    @Test func seekingBackHidesLaterBooksAgain() throws {
        let p = playback(hour: 12.5), h = history(books())
        let r = try HeatmapRenderTests.renderer([], h, visible: 20, right: 25)
        r.candleBuffer = p.candleBuffer
        let before = try HeatmapRenderTests.draw(r)
        for hour in [28, 21, 12.5] { p.seek(to: bookStart.addingTimeInterval(hour * self.hour)); r.notifyCandleBufferChanged(); _ = try HeatmapRenderTests.draw(r) }
        #expect(try HeatmapRenderTests.draw(r).isIdentical(to: before))
        // Leaving playback shows the whole history.
        r.candleBuffer = nil
        r.candles = candles()
        #expect(try HeatmapRenderTests.draw(r).litColumns(row: 300, over: 5).last == 799)
    }

    /// While playing, sizes already on screen may only change color as slowly as new books change the usual sizes.
    @Test func colorsStayCalmWhilePlaying() throws {
        let p = playback(hour: 6), h = history(books())
        let r = try HeatmapRenderTests.renderer([], h, visible: 20, right: 20)
        r.candleBuffer = p.candleBuffer
        var last = try HeatmapRenderTests.draw(r), largest = 0
        for _ in 0..<120 {
            p.advance(by: 4) // 4 minutes of market time a step
            r.notifyCandleBufferChanged()
            let now = try HeatmapRenderTests.draw(r)
            for y in stride(from: 60, to: 360, by: 10) { for x in stride(from: 5, to: 220, by: 20) { largest = max(largest, abs(now.light(x, y) - last.light(x, y))) } }
            last = now
        }
        #expect(p.currentTime! < bookStart.addingTimeInterval(20.5 * hour) && largest <= 12, "\(largest)")
    }

    @Test func theReadoutAndVoiceOverStopAtThePlayhead() throws {
        let p = playback(hour: 20 + 1.0 / 6), h = history(books())
        let limit = try #require(p.candleBuffer.motion.limitMs)
        #expect(limit == Int64(p.currentTime!.timeIntervalSince1970 * 1_000))
        func probe(_ hour: Double) -> OrderBookHistory.RestingSize? {
            OrderBookProbe.resting(at: CGPoint(x: (hour - 5) * 40, y: 300), size: CGSize(width: 800, height: 400), history: h, buffer: p.candleBuffer,
                                   viewport: ChartViewport(visibleCount: 20, rightEdge: 25, manualPriceRange: 80...120),
                                   sampleCount: p.candleBuffer.count, priceRange: (80, 120))
        }
        #expect(probe(20.1) != nil && probe(20.3) == nil && probe(20.7) == nil)
        #expect(try #require(probe(20.16)).size < 51) // the point reaches past the playhead, the books it covers don't
        let walls = h.newestWalls(until: limit)
        #expect(walls.bid?.price == 90 && (walls.bid?.size ?? 0) < 51)
        #expect(OrderBookReadout.summary(of: h, until: limit) == OrderBookReadout.summary(of: history(books().filter { $0.time <= p.currentTime! })))
        #expect(OrderBookReadout.summary(of: h, until: .min) == "No orders recorded")
    }

    @Test func onlyPlaybackSetsALimit() {
        #expect(ChartCandleBuffer(candles: candles()).motion.limitMs == nil)
        let empty = ChartPlayback(candles: [], clock: ManualClock())
        #expect(empty.candleBuffer.motion.limitMs == .min)
    }
}
