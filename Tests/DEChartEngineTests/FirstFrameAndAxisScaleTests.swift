import Foundation
import Testing
@testable import DEChartEngine

@Suite struct FirstFrameAndAxisScaleTests {
    let key = PriceCamera.Key(visibleCount: 60, rightEdge: nil, series: .candles, candles: 100, line: 0)

    @Test func priceCameraManualModeOverridesAndResetsToAutoFit() {
        var camera = PriceCamera()
        let auto1 = camera.update(target: (100, 120), key: key, dt: 0, smoothing: 0.35, animate: true)
        #expect(auto1 == (100, 120))
        #expect(!camera.isManual)

        // Switching to manual range holds the manual bounds regardless of target changes.
        let manual1 = camera.update(target: (100, 150), manualRange: (80, 140), key: key, dt: 1 / 120, smoothing: 0.35, animate: true)
        #expect(manual1 == (80, 140))
        #expect(camera.isManual)
        #expect(!camera.isMoving)

        // Resetting manualRange back to nil snaps cleanly to auto-fit target.
        let auto2 = camera.update(target: (100, 150), manualRange: nil, key: key, dt: 1 / 120, smoothing: 0.35, animate: true)
        #expect(auto2 == (100, 150))
        #expect(!camera.isManual)
        #expect(!camera.isMoving)
    }

    @Test func priceCameraGuardsInvalidManualAndTargetBounds() {
        var camera = PriceCamera()
        _ = camera.update(target: (10, 20), key: key, dt: 0, smoothing: 0.35, animate: true)

        // Invalid manual ranges (zero span, inverted, NaN, Inf) are ignored and fall back to auto-fit.
        #expect(camera.update(target: (10, 20), manualRange: (15, 15), key: key, dt: 1 / 120, smoothing: 0, animate: false) == (10, 20))
        #expect(!camera.isManual)
        #expect(camera.update(target: (10, 20), manualRange: (25, 15), key: key, dt: 1 / 120, smoothing: 0, animate: false) == (10, 20))
        #expect(camera.update(target: (10, 20), manualRange: (.nan, 20), key: key, dt: 1 / 120, smoothing: 0, animate: false) == (10, 20))
        #expect(camera.update(target: (10, 20), manualRange: (10, .infinity), key: key, dt: 1 / 120, smoothing: 0, animate: false) == (10, 20))

        // Invalid target bounds keep the previous valid range instead of propagating NaN/Inf.
        let kept = camera.update(target: (.nan, .infinity), key: key, dt: 1 / 120, smoothing: 0, animate: false)
        #expect(kept == (10, 20))
    }

    @Test func viewportPriceAxisScalingAndReset() {
        var vp = ChartViewport(visibleCount: 80)
        #expect(vp.isAutoPriceScale)

        // Factor 2.0 doubles the vertical span around midpoint 110.
        vp.scalePriceAxis(by: 2.0, around: (min: 100, max: 120))
        #expect(!vp.isAutoPriceScale)
        let widened = vp.manualPriceRange!
        #expect(abs(widened.lowerBound - 90) < 1e-9)
        #expect(abs(widened.upperBound - 130) < 1e-9)

        // Factor 0.5 halves the vertical span around midpoint 110.
        vp.scalePriceAxis(by: 0.5, around: (min: 100, max: 120))
        let tightened = vp.manualPriceRange!
        #expect(abs(tightened.lowerBound - 105) < 1e-9)
        #expect(abs(tightened.upperBound - 115) < 1e-9)

        // Non-finite or non-positive factors are ignored without corrupting manualPriceRange.
        vp.scalePriceAxis(by: 0, around: (min: 100, max: 120))
        vp.scalePriceAxis(by: -1, around: (min: 100, max: 120))
        vp.scalePriceAxis(by: .nan, around: (min: 100, max: 120))
        vp.scalePriceAxis(by: .infinity, around: (min: 100, max: 120))
        #expect(vp.manualPriceRange == tightened)

        // Reset restores auto-fit.
        vp.resetPriceScale()
        #expect(vp.isAutoPriceScale)
        #expect(vp.manualPriceRange == nil)
    }

    @MainActor @Test func gridAxesRespectsManualPriceRange() throws {
        let candles = ChartRendererTests.candles
        var vp = ChartViewport(visibleCount: 60)
        vp.setManualPriceRange(min: 50, max: 250)
        let axes = try #require(GridAxes.make(candles: candles, lineValues: nil, series: .candles,
                                              viewport: vp, size: CGSize(width: 400, height: 240)))
        #expect(axes.valueMin == 50)
        #expect(axes.valueMax == 250)
    }
}

@MainActor
@Suite struct FirstFrameCallbackTests {
    @Test func onFirstFramePresentedFiresExactlyOnceOnFirstRealFrame() async throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")

        var fireCount = 0
        renderer.onFirstFramePresented = {
            fireCount += 1
        }

        // Rendering with no candles does not produce a chart frame and should not fire yet.
        _ = renderer.snapshot(width: 120, height: 80)
        try await Task.sleep(for: .milliseconds(40))
        #expect(fireCount == 0)

        // First real frame with candles fires exactly once.
        renderer.candles = ChartRendererTests.candles
        _ = try #require(renderer.snapshot(width: 120, height: 80))
        try await Task.sleep(for: .milliseconds(40))
        #expect(fireCount == 1)

        // Subsequent frames must not fire again.
        _ = try #require(renderer.snapshot(width: 120, height: 80))
        try await Task.sleep(for: .milliseconds(40))
        #expect(fireCount == 1)

        // Reassigning onFirstFramePresented after frame 1 must not fire again.
        renderer.onFirstFramePresented = {
            fireCount += 1
        }
        _ = try #require(renderer.snapshot(width: 120, height: 80))
        try await Task.sleep(for: .milliseconds(40))
        #expect(fireCount == 1)
    }

    @Test func manualPriceRangeIsPublishedToLiveState() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = ChartRendererTests.candles
        let state = ChartLiveState()
        renderer.liveState = state

        var vp = ChartViewport(visibleCount: 60)
        vp.setManualPriceRange(min: 42, max: 188)
        renderer.viewport = vp
        _ = try #require(renderer.snapshot(width: 200, height: 120))
        #expect(state.snapshot.axisMin == 42)
        #expect(state.snapshot.axisMax == 188)

        vp.resetPriceScale()
        renderer.viewport = vp
        _ = try #require(renderer.snapshot(width: 200, height: 120))
        #expect(state.snapshot.axisMin != 42)
        #expect(state.snapshot.axisMax != 188)
    }
}
