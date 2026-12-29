import CoreGraphics
import Foundation
import os
import QuartzCore
import SwiftUI
import Testing
@testable import DEChartEngine

/// Prints frame costs when DECHART_DEPTH_TIMING is set. Meaningful in Release only.
@MainActor @Suite struct DepthTimingTests {
    private struct Samples { var prepare: [Double] = [], encode: [Double] = [], gpu: [Double] = [] }

    private static func median(_ values: [Double]) -> Double { values.isEmpty ? .nan : values.sorted()[values.count / 2] }
    private static func ms(_ seconds: Double) -> String { String(format: "%.3f", seconds * 1000) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DECHART_DEPTH_TIMING"] != nil))
    func frameCosts() throws {
        for (name, effects) in [("depth", ChartEffects.depth), ("neon", ChartPreset.neon.effects)] {
            for levels in [20, 1_000, 5_000] {
                let books = (0..<8).map { DepthSample.realistic(tick: levels > 20 ? 0.1 : 1, levels: levels, salt: $0) }
                for newBookEvery in [1, 6] {
                    let renderer = DepthChartRenderer()
                    renderer.effects = effects
                    let samples = OSAllocatedUnfairLock(initialState: Samples())
                    renderer.core.onTiming = { p, e in samples.withLock { $0.prepare.append(p); $0.encode.append(e) } }
                    renderer.core.onGPUTime = { t in samples.withLock { $0.gpu.append(t) } }
                    for frame in 0..<240 {
                        if frame % newBookEvery == 0 { renderer.book = books[frame / newBookEvery % books.count] }
                        _ = renderer.snapshot(width: 2400, height: 1200, scale: 2, time: Double(frame) / 120, animated: true)
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                    let s = samples.withLock { $0 }
                    print("TIMING \(name) levels=\(levels) book every \(newBookEvery) frame(s): prepare \(Self.ms(Self.median(s.prepare))) ms, encode+commit \(Self.ms(Self.median(s.encode))) ms, GPU \(Self.ms(Self.median(s.gpu))) ms (n=\(s.gpu.count))")
                }
            }
        }
        // Main thread: handing over a book, and redrawing the labels.
        for levels in [20, 5_000] {
            let books = (0..<8).map { DepthSample.realistic(tick: 0.1, levels: levels, salt: $0) }
            let renderer = DepthChartRenderer()
            let state = DepthFrameState()
            renderer.frameState = state
            var assign: [Double] = [], labels: [Double] = []
            for i in 0..<100 {
                let t0 = CACurrentMediaTime()
                renderer.book = books[i % 8]
                assign.append(CACurrentMediaTime() - t0)
            }
            _ = renderer.snapshot(width: 1800, height: 840)
            let image = ImageRenderer(content: DepthOverlay(frame: try #require(state.frame), style: DepthChartStyle(), size: CGSize(width: 900, height: 420))
                .frame(width: 900, height: 420))
            image.scale = 2
            for i in 0..<60 {
                image.content = DepthOverlay(frame: try #require(state.frame), style: DepthChartStyle(), size: CGSize(width: 900, height: 420),
                                             pointer: CGPoint(x: 100 + i, y: 50)).frame(width: 900, height: 420)
                let t0 = CACurrentMediaTime()
                _ = image.cgImage
                labels.append(CACurrentMediaTime() - t0)
            }
            let spoken = DepthSpokenValue()
            var describe: [Double] = []
            for i in 0..<100 {
                let t0 = CACurrentMediaTime()
                _ = spoken.text(for: books[i % 8])
                describe.append(CACurrentMediaTime() - t0)
            }
            print("TIMING main thread levels=\(levels): set book \(Self.ms(Self.median(assign))) ms, VoiceOver text \(Self.ms(Self.median(describe))) ms, labels rasterized on the CPU \(Self.ms(Self.median(labels))) ms")
        }
    }
}
