import CoreGraphics
import Foundation
import Testing
@testable import DEChartEngine

/// Deterministic values for the tests below.
private struct LCG {
    var state: UInt64
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
}

private func sampleCandles(_ count: Int, seed: UInt64 = 7) -> [ChartCandle] {
    var rng = LCG(state: seed)
    var price = 50_000.0
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    return (0..<count).map { i in
        let open = price
        price += (rng.next() - 0.5) * 120
        let high = max(open, price) + rng.next() * 40
        let low = min(open, price) - rng.next() * 40
        return ChartCandle(time: start.addingTimeInterval(Double(i) * 60), open: open, high: high, low: low, close: price)
    }
}

@Suite struct RangeIndexTests {
    @Test func matchesALinearScan() {
        var rng = LCG(state: 42)
        var values = (0..<1000).map { _ in rng.next() * 100 }
        var index = RangeIndex()
        index.update(count: values.count, from: 0, low: { values[$0] }, high: { values[$0] })
        for _ in 0..<300 {
            let a = Int(rng.next() * 1000), b = Int(rng.next() * 1000)
            let lo = min(a, b), hi = max(a, b) + 1
            let slice = values[lo..<min(hi, values.count)]
            let r = index.query(lo, hi)
            #expect(r?.min == slice.min() && r?.max == slice.max())
        }
    }

    @Test func updatesTheLiveTailAndAppends() {
        var values = (0..<300).map { Double($0 % 17) }
        var index = RangeIndex()
        index.update(count: values.count, from: 0, low: { values[$0] }, high: { values[$0] })
        values[299] = 1_000
        values.append(-1_000)
        index.update(count: values.count, from: 299, low: { values[$0] }, high: { values[$0] })
        #expect(index.query(290, 301)! == (-1_000, 1_000))
        #expect(index.query(0, 299)! == (0, 16))
        // Growing past the capacity rebuilds the tree.
        values += (0..<2_000).map { Double($0) }
        index.update(count: values.count, from: 301, low: { values[$0] }, high: { values[$0] })
        #expect(index.query(0, values.count)! == (-1_000, 1_999))
        // Shrinking drops the old samples.
        values = Array(values.prefix(200))
        index.update(count: values.count, from: 200, low: { values[$0] }, high: { values[$0] })
        #expect(index.query(0, 5_000)! == (0, 16))
    }

    @Test func ignoresNonFiniteValues() {
        let values: [Double] = [.nan, 3, .infinity, 1, .nan]
        var index = RangeIndex()
        index.update(count: values.count, from: 0, low: { values[$0] }, high: { values[$0] })
        #expect(index.query(0, 5)! == (1, 3))
        #expect(index.query(4, 5) == nil)
    }

    /// The renderer's auto-fit (segment tree) must equal the labels' range (linear scan), or the grid and labels drift apart.
    @Test func autoFitMatchesTheLabelRange() {
        let candles = sampleCandles(800)
        var lows = RangeIndex(), lines = RangeIndex()
        lows.update(count: candles.count, from: 0, low: { candles[$0].low }, high: { candles[$0].high })
        lines.update(count: candles.count, from: 0, low: { candles[$0].close }, high: { candles[$0].close })
        for (visible, right) in [(120.0, nil), (37.5, 400.25), (900.0, 300.0), (10.0, 805.0)] as [(Double, Double?)] {
            let vp = ChartViewport(visibleCount: visible, rightEdge: right)
            let (lo, hi) = vp.visibleRange(candleCount: candles.count)
            let first = max(0, Int(lo.rounded(.down))), last = Int(hi.rounded(.up))
            for series in [ChartSeries.candles, .line, .candlesAndLine] {
                var low = Double.infinity, high = -Double.infinity
                if series.contains(.candles), let r = lows.query(first, min(last, candles.count)) { low = min(low, r.min); high = max(high, r.max) }
                if series.contains(.line), let r = lines.query(first, min(last, candles.count)) { low = min(low, r.min); high = max(high, r.max) }
                let tree = ChartViewport.padded(low: low, high: high)
                let scan = ChartViewport.displayRange(candles: candles, lineValues: nil, series: series, lo: lo, hi: hi)
                #expect(tree?.min == scan?.min && tree?.max == scan?.max)
            }
        }
    }
}

@MainActor @Suite struct ShaderCameraTests {
    private func renderer(_ candles: [ChartCandle]) -> ChartRenderer {
        let r = ChartRenderer()
        r.series = .candlesAndLine
        r.viewport = ChartViewport(visibleCount: 90)
        r.candles = candles
        return r
    }

    /// Data is uploaded once and patched from the first changed sample; the result must match a fresh upload.
    @MainActor @Test func incrementalUpdatesMatchAFreshUpload() throws {
        let all = sampleCandles(400)
        var live = Array(all.prefix(390))
        let incremental = renderer(live)
        // Render a few frames so every frame slot holds the older data.
        for _ in 0..<4 { _ = incremental.snapshot(width: 640, height: 320) }
        live[389].close += 55
        live[389].high = max(live[389].high, live[389].close)
        live += all[390...]
        incremental.candles = live
        var image: CGImage?
        for _ in 0..<4 { image = incremental.snapshot(width: 640, height: 320) }

        let fresh = renderer(live)
        let a = try ChartRendererTests.pixels(try #require(image))
        let b = try ChartRendererTests.pixels(try #require(fresh.snapshot(width: 640, height: 320)))
        #expect(a == b)
    }

    /// Panning moves only the camera; the image must match a renderer that starts at the panned viewport.
    @MainActor @Test func panningMatchesAFreshRender() throws {
        let candles = sampleCandles(500)
        let panned = renderer(candles)
        _ = panned.snapshot(width: 640, height: 320)
        var vp = panned.viewport
        vp.pan(byCandles: 123.4, candleCount: candles.count)
        panned.viewport = vp

        let fresh = renderer(candles)
        fresh.viewport = vp
        let a = try ChartRendererTests.pixels(try #require(panned.snapshot(width: 640, height: 320)))
        let b = try ChartRendererTests.pixels(try #require(fresh.snapshot(width: 640, height: 320)))
        #expect(a == b)
    }

    @Test func firstDifference() {
        #expect(ChartRenderCore.firstDifference([1, 2, 3], [1, 2, 3, 4]) == 3)
        #expect(ChartRenderCore.firstDifference([1, 2, 3], [1, 9, 3]) == 1)
        #expect(ChartRenderCore.firstDifference([1, 2, 3], [1, 2]) == 2)
        #expect(ChartRenderCore.firstDifference([Int](), [1]) == 0)
    }
}

@Suite struct PerfTests {
    @Test func summaryPercentiles() {
        let s = PerfSummary(seconds: (1...100).map { Double($0) / 1000 })
        #expect(abs(s.avg - 50.5) < 1e-9)
        #expect(s.p99 == 100)
        #expect(s.worst == 100)
        #expect(s.count == 100)
    }

    @Test func recorderReportsFrameRate() {
        let recorder = PerfRecorder()
        #expect(recorder.drainIfDue(now: 10) == nil) // first call starts the window
        for i in 0..<60 { recorder.draw(at: 10 + Double(i) / 120) }
        recorder.frame(cpu: 0.001, prepare: 0.0005, encode: 0.0004, wait: 0)
        #expect(recorder.drainIfDue(now: 10.2) == nil) // not due yet
        let stats = recorder.drainIfDue(now: 10.5)
        #expect(stats != nil)
        #expect(abs((stats?.fps ?? 0) - 120) < 0.5)
        #expect(stats?.cpu.count == 1)
    }
}
