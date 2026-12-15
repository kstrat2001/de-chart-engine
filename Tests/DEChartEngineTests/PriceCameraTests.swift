import Foundation
import Testing
@testable import DEChartEngine

@Suite struct PriceCameraTests {
    let key = PriceCamera.Key(visibleCount: 60, rightEdge: nil, series: .candles, candles: 100, line: 0)

    @Test func firstFrameAndDisabledSmoothingSnap() {
        var camera = PriceCamera()
        #expect(camera.update(target: (0, 10), key: key, dt: 0, smoothing: 0.35, animate: true) == (0, 10))
        let r = camera.update(target: (0, 20), key: key, dt: 1 / 120, smoothing: 0, animate: true)
        #expect(r == (0, 20))
    }

    @Test func aNewHighEasesTheTopAndSettlesExactly() {
        var camera = PriceCamera()
        _ = camera.update(target: (0, 10), key: key, dt: 0, smoothing: 0.35, animate: true)
        var r = camera.update(target: (0, 14), key: key, dt: 1 / 120, smoothing: 0.35, animate: true)
        #expect(r.max > 10 && r.max < 14)
        #expect(r.min == 0)
        #expect(camera.isMoving)
        var previous = r.max
        for _ in 0..<600 where camera.isMoving {
            r = camera.update(target: (0, 14), key: key, dt: 1 / 120, smoothing: 0.35, animate: true)
            #expect(r.max >= previous)
            previous = r.max
        }
        #expect(!camera.isMoving)
        #expect(r == (0, 14))
    }

    @Test func frameRateDoesNotChangeTheResult() {
        func run(hz: Double) -> Double {
            var camera = PriceCamera()
            _ = camera.update(target: (0, 10), key: key, dt: 0, smoothing: 0.35, animate: true)
            var r = (min: 0.0, max: 10.0)
            for _ in 0..<Int(hz * 0.2) { r = camera.update(target: (-2, 14), key: key, dt: 1 / hz, smoothing: 0.35, animate: true) }
            return r.max - r.min
        }
        #expect(abs(run(hz: 60) - run(hz: 120)) < 1e-9)
        #expect(abs(run(hz: 120) - run(hz: 240)) < 1e-9)
    }

    @Test func panZoomSeriesAndReloadsSnap() {
        func after(_ change: (inout PriceCamera.Key) -> Void) -> (min: Double, max: Double) {
            var camera = PriceCamera()
            _ = camera.update(target: (0, 10), key: key, dt: 0, smoothing: 0.35, animate: true)
            var k = key
            change(&k)
            return camera.update(target: (0, 30), key: k, dt: 1 / 120, smoothing: 0.35, animate: true)
        }
        #expect(after { $0.visibleCount = 30 } == (0, 30))
        #expect(after { $0.rightEdge = 80 } == (0, 30))
        #expect(after { $0.series = .line } == (0, 30))
        #expect(after { $0.candles = 400 } == (0, 30))
        // Following the newest candle adds one candle: that eases.
        var camera = PriceCamera()
        _ = camera.update(target: (0, 10), key: key, dt: 0, smoothing: 0.35, animate: true)
        var k = key; k.candles += 1
        #expect(camera.update(target: (0, 30), key: k, dt: 1 / 120, smoothing: 0.35, animate: true).max < 30)
    }

    @Test func aDifferentMarketSnaps() {
        var camera = PriceCamera()
        _ = camera.update(target: (0, 10), key: key, dt: 0, smoothing: 0.35, animate: true)
        #expect(camera.update(target: (60_000, 61_000), key: key, dt: 1 / 120, smoothing: 0.35, animate: true) == (60_000, 61_000))
    }

    @Test func offscreenSnapshotsShowTheTarget() {
        var camera = PriceCamera()
        _ = camera.update(target: (0, 10), key: key, dt: 0, smoothing: 0.35, animate: true)
        #expect(camera.update(target: (0, 14), key: key, dt: 0, smoothing: 0.35, animate: false) == (0, 14))
    }
}

@MainActor
@Suite struct PriceCameraRenderingTests {
    @Test func axisSmoothingIsAManifestParameter() {
        let effects = ChartEffects.standard
        #expect(effects.float("live", "axisSmoothing") > 0)
        #expect(EffectLibrary.live.parameters.contains { $0.key == "axisSmoothing" })
    }

    @Test func theDrawnRangeEasesAndIsPublishedForTheLabels() async throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        var candles = ChartRendererTests.candles
        renderer.candles = candles
        renderer.viewport = ChartViewport(visibleCount: 45)
        let state = ChartLiveState()
        renderer.liveState = state
        var effects = ChartEffects.standard
        effects.set(.float(0.5), "live", "axisSmoothing")
        effects.set(.float(0), "live", "pulse")
        renderer.effects = effects

        _ = try #require(renderer.animatedSnapshot(width: 300, height: 150))
        let before = try #require(state.snapshot.axisMax)
        // A spike well above everything: the target range grows, the drawn range follows gradually.
        candles[candles.count - 1].high = 200
        renderer.candles = candles
        try await Task.sleep(for: .milliseconds(30))
        _ = try #require(renderer.animatedSnapshot(width: 300, height: 150))
        let early = try #require(state.snapshot.axisMax)
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            _ = try #require(renderer.animatedSnapshot(width: 300, height: 150))
        }
        let settled = try #require(state.snapshot.axisMax)
        #expect(early > before)
        #expect(early < settled)
        #expect(settled > 200)
        // A plain snapshot shows the target at once and publishes the same range.
        _ = try #require(renderer.snapshot(width: 300, height: 150))
        #expect(abs(try #require(state.snapshot.axisMax) - settled) < 1e-6)
    }
}
