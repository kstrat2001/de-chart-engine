import Foundation
import Testing
import simd
@testable import DEChartEngine

@Suite struct LiveCandleEasingTests {
    @Test func noTimeMeansNoMovementAndNoSmoothingMeansInstant() {
        #expect(LiveCandleEasing.alpha(dt: 0, smoothing: 0.12) == 0)
        #expect(LiveCandleEasing.alpha(dt: 0.001, smoothing: 0) == 1)
    }

    @Test func smoothingIsTheTimeToNinetyFivePercent() {
        let a = LiveCandleEasing.alpha(dt: 0.12, smoothing: 0.12)
        #expect(abs(a - (1 - exp(-3.0))) < 1e-12)
        #expect(a > 0.949 && a < 0.951)
    }

    @Test func frameRateDoesNotChangeTheResult() {
        let start = SIMD4<Double>(100, 101, 99, 100), target = SIMD4<Double>(100, 110, 99, 108)
        func run(hz: Double, seconds: Double) -> SIMD4<Double> {
            var value = start
            for _ in 0..<Int((hz * seconds).rounded()) {
                value = LiveCandleEasing.step(value, toward: target, dt: 1 / hz, smoothing: 0.2, epsilon: 0).value
            }
            return value
        }
        let at60 = run(hz: 60, seconds: 0.1), at120 = run(hz: 120, seconds: 0.1), at240 = run(hz: 240, seconds: 0.1)
        for i in 0..<4 {
            #expect(abs(at60[i] - at120[i]) < 1e-9)
            #expect(abs(at120[i] - at240[i]) < 1e-9)
        }
    }

    @Test func movesMonotonicallyAndSettlesExactly() {
        let target = SIMD4<Double>(100, 110, 99, 108)
        var value = SIMD4<Double>(100, 100, 100, 100)
        var previousClose = value.w
        var settled = false
        for _ in 0..<600 {
            (value, settled) = LiveCandleEasing.step(value, toward: target, dt: 1 / 120, smoothing: 0.12, epsilon: 1e-3)
            #expect(value.w >= previousClose)
            previousClose = value.w
            if settled { break }
        }
        #expect(settled)
        #expect(value == target)
    }

    @Test func wickAlwaysCoversTheBody() {
        // The close moves up faster than the high is allowed to lag: the wick must not end below the body.
        var value = SIMD4<Double>(100, 100, 100, 100)
        for _ in 0..<30 {
            value = LiveCandleEasing.step(value, toward: SIMD4(100, 120, 90, 120), dt: 1 / 120, smoothing: 0.3, epsilon: 0).value
            #expect(value.y >= max(value.x, value.w))
            #expect(value.z <= min(value.x, value.w))
        }
    }
}

@Suite struct LiveCandleAnimatorTests {
    private func advance(_ animator: inout LiveCandleAnimator, _ targets: [SIMD4<Double>], dt: Double = 1 / 120, smoothing: Double = 0.12) -> [Int] {
        animator.advance(count: targets.count, target: { targets[$0] }, dt: dt, smoothing: smoothing, epsilon: 1e-6)
    }

    @Test func firstDataIsShownAsIs() {
        var animator = LiveCandleAnimator()
        let t = SIMD4<Double>(10, 12, 9, 11)
        _ = advance(&animator, [t, t])
        #expect(animator.displayed[1] == t)
    }

    @Test func formingCandleEasesTowardNewValues() {
        var animator = LiveCandleAnimator()
        var targets = [SIMD4<Double>(10, 12, 9, 11)]
        _ = advance(&animator, targets)
        targets[0] = SIMD4(10, 14, 9, 13)
        _ = advance(&animator, targets)
        let shown = animator.displayed[0]!
        #expect(shown.w > 11 && shown.w < 13)
        #expect(shown.y > 12 && shown.y < 14)
        for _ in 0..<300 { _ = advance(&animator, targets) }
        #expect(animator.displayed[0] == targets[0])   // still tracked while it is the newest
    }

    @Test func newCandleGrowsFromItsOpen() {
        var animator = LiveCandleAnimator()
        var targets = [SIMD4<Double>(10, 12, 9, 11)]
        _ = advance(&animator, targets)
        targets.append(SIMD4(11, 15, 11, 14))
        _ = advance(&animator, targets, dt: 0.001)
        let shown = animator.displayed[1]!
        #expect(abs(shown.x - 11) < 1e-9)
        #expect(shown.w < 11.1)          // not yet at its close
        #expect(shown.y < 11.1)          // nor its high
    }

    @Test func olderCandleRetiresOnceItLandsAndIsReported() {
        var animator = LiveCandleAnimator()
        var targets = [SIMD4<Double>(10, 12, 9, 11)]
        _ = advance(&animator, targets)
        targets[0] = SIMD4(10, 12, 9, 12)             // the final candle message
        targets.append(SIMD4(12, 12, 12, 12))
        var retired: [Int] = []
        for _ in 0..<600 where !retired.contains(0) { retired += advance(&animator, targets) }
        #expect(retired.contains(0))
        #expect(animator.displayed[0] == nil)
        #expect(animator.displayed[1] != nil)
    }

    @Test func aJumpOrResetRewritesTheOldCandles() {
        var animator = LiveCandleAnimator()
        let t = SIMD4<Double>(10, 12, 9, 11)
        _ = advance(&animator, [t, t, t])
        let retired = advance(&animator, [t, t, t, t, t, t])     // history prepended or symbol changed: not "one more"
        #expect(retired.contains(2))
        #expect(animator.displayed.keys.sorted() == [5])
        #expect(animator.reset() == [5])
        #expect(animator.displayed.isEmpty)
    }
}

@MainActor
@Suite struct LiveCandleRenderingTests {
    @Test func manifestIsRegisteredWithDefaults() {
        #expect(EffectLibrary.builtIn.map(\.id).contains("live"))
        let effects = ChartEffects.standard
        #expect(effects.isEnabled("live"))
        #expect(effects.bool("live", "priceLine"))
        #expect(effects.float("live", "smoothing") > 0)
    }

    @Test func priceLineIsDrawnAtTheLastCloseAndColoredByDirection() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = ChartRendererTests.candles           // the last candle closes below its open: down
        renderer.viewport = ChartViewport(visibleCount: 45)
        let state = ChartLiveState()
        renderer.liveState = state
        var effects = ChartEffects.standard
        effects.setEnabled(false, "grid")
        effects.set(.float(0), "live", "pulse")
        effects.set(.float(1), "live", "lineOpacity")

        renderer.effects = effects
        let on = try ChartRendererTests.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let shown = state.snapshot
        #expect(shown.isVisible && !shown.isUp)
        #expect(shown.price == ChartRendererTests.candles.last!.close)
        #expect(shown.yFraction > 0 && shown.yFraction < 1)

        effects.set(.toggle(false), "live", "priceLine")
        renderer.effects = effects
        let off = try ChartRendererTests.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let isDown: (Int, Int, Int) -> Bool = { r, g, _ in r > 150 && g < 140 }
        // The dashed line crosses the whole width; the candles alone can't produce that many extra pixels.
        #expect(ChartRendererTests.count(on, where: isDown) > ChartRendererTests.count(off, where: isDown) + 80)

        // The line's row: the same as the label's position.
        let row = 200 - Int((shown.yFraction * 200).rounded())
        let sample = (max(0, row - 2)...min(199, row + 2)).reduce(0) { total, y in
            total + stride(from: 0, to: 400, by: 1).filter { x in isDown(Int(on[(y * 400 + x) * 4]), Int(on[(y * 400 + x) * 4 + 1]), Int(on[(y * 400 + x) * 4 + 2])) }.count
        }
        #expect(sample > 120)
    }

    @Test func switchingLiveOffRemovesItsLabel() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = ChartRendererTests.candles
        let state = ChartLiveState()
        renderer.liveState = state
        var effects = ChartEffects.standard
        effects.setEnabled(false, "live")
        renderer.effects = effects
        _ = renderer.snapshot(width: 200, height: 100)
        #expect(!state.snapshot.isVisible)
    }

    @Test func labelTextUsesTheAxisPrecision() {
        let state = ChartLiveState()
        var s = ChartLiveState.Snapshot()
        s.isVisible = true; s.price = 1234.5678; s.fractionDigits = 1
        state.set(s)
        #expect(state.text == "1,234.6")
        s.fractionDigits = 3
        state.set(s)
        #expect(state.text == "1,234.568")
    }

    @Test func theFormingCandleEasesOnTheRenderClock() async throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        var candles = ChartRendererTests.candles
        renderer.candles = candles
        renderer.viewport = ChartViewport(visibleCount: 45)
        let state = ChartLiveState()
        renderer.liveState = state
        var effects = ChartEffects.standard
        effects.set(.float(0.4), "live", "smoothing")
        effects.set(.float(0), "live", "pulse")
        renderer.effects = effects

        _ = try #require(renderer.animatedSnapshot(width: 300, height: 150))
        let before = state.snapshot.yFraction
        // The last candle's close moves up within its range: the label and line start from the old price.
        candles[candles.count - 1].close = 141.6
        renderer.candles = candles
        try await Task.sleep(for: .milliseconds(30))
        let earlyImage = try #require(renderer.animatedSnapshot(width: 300, height: 150))
        let early = state.snapshot
        // A frame never advances the animation by more than 0.1 s, so give it a few.
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100))
            _ = try #require(renderer.animatedSnapshot(width: 300, height: 150))
        }
        let settledImage = try #require(renderer.animatedSnapshot(width: 300, height: 150))
        let settled = state.snapshot
        #expect(early.yFraction > before)
        #expect(early.yFraction < settled.yFraction)             // on its way, not there yet
        #expect(settled.price == 141.6)
        #expect(settled.isUp)
        // A plain snapshot shows the targets at once.
        let plainImage = try #require(renderer.snapshot(width: 300, height: 150))
        #expect(abs(state.snapshot.yFraction - settled.yFraction) < 1e-6)
        // The drawn candle follows the same easing: mid-way it differs from the final picture, settled it is identical.
        let early_ = try ChartRendererTests.pixels(earlyImage), settled_ = try ChartRendererTests.pixels(settledImage)
        let plain_ = try ChartRendererTests.pixels(plainImage)
        #expect(early_ != plain_)
        #expect(settled_ == plain_)
    }
}
