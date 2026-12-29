import Foundation
import Metal
import Testing
import os
@testable import DEChartEngine

/// Prints timings when DECHART_HEATMAP_PERF is set (TEST_RUNNER_DECHART_HEATMAP_PERF=1 for xcodebuild). Run in release.
@MainActor @Suite(.serialized) struct HeatmapPerfTests {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["DECHART_HEATMAP_PERF"] != nil

    private func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }

    private func measureFrame(_ r: ChartRenderer, width: Int, height: Int) -> (prepare: Double, encode: Double, gpu: Double)? {
        let done = DispatchSemaphore(value: 0)
        let gpu = OSAllocatedUnfairLock(initialState: 0.0)
        r.core.offscreenGPUTime = { time in
            gpu.withLock { $0 = time }
            done.signal()
        }
        guard r.snapshot(width: width, height: height) != nil, done.wait(timeout: .now() + 2) == .success else { return nil }
        return (r.core.offscreenTiming.prepare, r.core.offscreenTiming.encode, gpu.withLock { $0 })
    }

    @Test(.enabled(if: enabled)) func frameCost() throws {
        for levels in [20, 100, 400] {
            let scene = HeatmapScene(candles: 1_000, booksPerCandle: 10, levels: levels, bucket: levels == 400 ? 5 : 10)
            let clock = ContinuousClock()
            // 400 levels at a $5 step, shown in $25 buckets, and raw.
            for bucket in levels == 400 ? [5.0, 25.0] : [10.0] {
                var history = OrderBookHistory(bucketSize: bucket)
                var appends: [Double] = []
                for book in scene.books {
                    let t = clock.now
                    history.append(book)
                    appends.append((clock.now - t) / .microseconds(1))
                }
                let worst = appends.sorted().suffix(10).first!
                print(String(format: "PERF levels %d bucket %.0f: append median %.1f us, p99.9 %.1f us, %.2f MB for %d snapshots", levels, bucket,
                             median(appends), worst, Double(history.byteCount) / 1e6, history.count))
                for visible in [120.0, 1_000] {
                    let r = ChartRenderer()
                    r.candles = scene.candles
                    r.orderBook = history
                    var line = "PERF   \(Int(visible)) candles:"
                    for on in [false, true] {
                        r.effects.setEnabled(on, "heatmap")
                        var prepare: [Double] = [], encode: [Double] = [], gpu: [Double] = []
                        for i in 0..<240 {
                            // Every frame pans, so nothing is cached.
                            r.viewport = ChartViewport(visibleCount: visible, rightEdge: 1_000 - Double(i % 7) * 0.37)
                            let t = try #require(measureFrame(r, width: 3_200, height: 1_600))
                            if i > 20 { prepare.append(t.prepare * 1e6); encode.append(t.encode * 1e6); gpu.append(t.gpu * 1e6) }
                        }
                        line += String(format: " %@ prepare %.1f us, encode %.1f us, GPU %.0f us;", on ? "on" : "off", median(prepare), median(encode), median(gpu))
                    }
                    print(line, "draws", r.core.heatmapDrawCount)
                }
                history = OrderBookHistory()
            }
        }
    }

    /// A day of a book with 20 levels a side, at one and at two snapshots a second.
    @Test(.enabled(if: enabled)) func memoryForADay() {
        let minutes = 1_440
        let scene = HeatmapScene(candles: minutes, booksPerCandle: 120, levels: 20, bucket: 10)
        for (name, every) in [("1/s", 2), ("2/s", 1)] {
            let history = OrderBookHistory(bucketSize: 10, memoryBudget: 1 << 30)
            for (i, book) in scene.books.enumerated() where i % every == 0 { history.append(book) }
            print(String(format: "PERF day at %@: %.1f MB, %d snapshots, %.0f bytes each", name, Double(history.byteCount) / 1e6, history.count,
                         Double(history.byteCount) / Double(history.count)))
        }
    }
}
