import Foundation
import Testing
import os
@testable import DEChartEngine

/// Prints the README's speed table. Run it in release on a Mac that is doing nothing else:
/// `DECHART_SPEED=1 swift test -c release -Xswiftc -enable-testing --filter SpeedTests`
@MainActor @Suite(.serialized) struct SpeedTests {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["DECHART_SPEED"] != nil

    private struct Case {
        var name: String
        var candles: Int
        var visible: Double
        var series: ChartSeries = .candles
        var preset = ChartPreset.classic
    }

    private func history(_ count: Int) -> [ChartCandle] {
        var rng = SeededGenerator(seed: 9)
        var price = 47_000.0
        return (0..<count).map { i in
            let open = price
            price *= 1 + Double.random(in: -0.002...0.002, using: &rng)
            return ChartCandle(time: Date(timeIntervalSince1970: 1_800_000_000 + Double(i) * 60), open: open, high: max(open, price) * 1.0006,
                               low: min(open, price) * 0.9994, close: price, volume: Double.random(in: 1...60, using: &rng))
        }
    }

    @Test(.enabled(if: enabled)) func table() throws {
        let cases = [
            Case(name: "120 of 1,000 candles", candles: 1_000, visible: 120),
            Case(name: "120 of 100,000 candles", candles: 100_000, visible: 120),
            Case(name: "3,000 of 100,000 candles", candles: 100_000, visible: 3_000),
            Case(name: "Neon line, 120 of 100,000", candles: 100_000, visible: 120, series: .line, preset: .neon),
            Case(name: "Neon line, 3,000 of 100,000", candles: 100_000, visible: 3_000, series: .line, preset: .neon),
        ]
        let charts = cases.map { item in
            let chart = ChartRenderer(), buffer = ChartCandleBuffer(maxCandles: .max)
            _ = buffer.replaceAll(history(item.candles))
            chart.candleBuffer = buffer
            chart.series = item.series
            chart.effects = item.preset.effects
            return (chart: chart, buffer: buffer)
        }
        var times = [[(tick: Double, cpu: Double, gpu: Double)]](repeating: [], count: cases.count)
        // The cases take turns, so a change in the Mac's clock speed meets all of them.
        for round in 0..<12 {
            for (index, item) in cases.enumerated() {
                let (chart, buffer) = charts[index]
                let done = DispatchSemaphore(value: 0), gpu = OSAllocatedUnfairLock(initialState: 0.0)
                chart.core.offscreenGPUTime = { time in gpu.withLock { $0 = time }; done.signal() }
                for frame in 0..<60 {
                    // Every frame has a new price and another position, so nothing can be reused.
                    var last = try #require(buffer.last)
                    last.close = last.open * (1 + 0.0005 * sin(Double(round * 60 + frame) / 7))
                    let start = ContinuousClock.now
                    _ = buffer.merge(last)
                    chart.notifyCandleBufferChanged()
                    let tick = (ContinuousClock.now - start) / .milliseconds(1)
                    chart.viewport = ChartViewport(visibleCount: item.visible, rightEdge: Double(item.candles) - Double(frame % 7) * 0.37)
                    guard chart.snapshot(width: 2_880, height: 1_800) != nil, done.wait(timeout: .now() + 2) == .success else {
                        Issue.record("no frame for \(item.name)")
                        return
                    }
                    if frame >= 10 {
                        let timing = chart.core.offscreenTiming
                        times[index].append((tick, (timing.prepare + timing.encode) * 1e3, gpu.withLock { $0 } * 1e3))
                    }
                }
            }
        }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        func high(_ values: [Double]) -> Double { values.sorted()[values.count * 99 / 100] }
        for (item, times) in zip(cases, times) {
            print(String(format: "SPEED %@: new price %.4f ms, CPU %.3f ms (p99 %.3f), GPU %.2f ms (p99 %.2f), %d frames", item.name,
                         median(times.map(\.tick)), median(times.map(\.cpu)), high(times.map(\.cpu)), median(times.map(\.gpu)), high(times.map(\.gpu)), times.count))
        }
    }
}
