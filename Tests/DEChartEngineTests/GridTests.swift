import CoreGraphics
import Foundation
import Testing
@testable import DEChartEngine

private let utc = TimeZone(identifier: "UTC")!
/// 2026-01-01 00:00 UTC.
private let epoch2026 = 1_767_225_600.0

private func candles(count: Int, interval: Double) -> [ChartCandle] {
    (0..<count).map { i in
        let p = 100 + 10 * sin(Double(i) / 9)
        return ChartCandle(time: Date(timeIntervalSince1970: epoch2026 + Double(i) * interval),
                           open: p, high: p + 2, low: p - 2, close: p + 1)
    }
}

@Suite struct GridTicksTests {
    @Test func niceStepsAreOneTwoOrFive() {
        #expect(GridTicks.niceStep(span: 1, targetCount: 5) == 0.2)
        #expect(GridTicks.niceStep(span: 7, targetCount: 5) == 1)
        #expect(GridTicks.niceStep(span: 13.5, targetCount: 5) == 2)
        #expect(GridTicks.niceStep(span: 1763.1, targetCount: 5) == 500)
        #expect(GridTicks.niceStep(span: 0.37, targetCount: 6) == 0.05)
        #expect(GridTicks.niceStep(span: 40, targetCount: 5) == 10)
        for exponent in -6...9 {
            for m in stride(from: 1.0, to: 10.0, by: 0.37) {
                let step = GridTicks.niceStep(span: m * pow(10, Double(exponent)), targetCount: 6)
                let mantissa = step / pow(10, floor(log10(step) + 1e-9))
                #expect([1.0, 2.0, 5.0].contains { abs($0 - mantissa) < 1e-6 }, "step \(step)")
            }
        }
        #expect(GridTicks.niceStep(span: 0, targetCount: 5) == 1)
    }

    @Test func priceTicksStayInRangeAndAreRound() {
        let axis = GridTicks.priceAxis(min: 43_710.4, max: 45_473.5, targetCount: 5)
        #expect(axis.step == 500)
        #expect(axis.ticks.map(\.value) == [44_000, 44_500, 45_000])
        #expect(axis.ticks.map(\.isMajor) == [true, false, true])
        #expect(axis.fractionDigits == 0)

        let small = GridTicks.priceAxis(min: 0.1234, max: 0.1301, targetCount: 5)
        #expect(small.step == 0.001)
        #expect(small.fractionDigits == 3)
        #expect(small.label(0.125) == "0.125")
        #expect(small.ticks.first!.value >= 0.1234 && small.ticks.last!.value <= 0.1301)

        let half = GridTicks.priceAxis(min: 10.1, max: 13.9, targetCount: 7)
        #expect(half.step == 0.5)
        #expect(half.fractionDigits == 1)
    }

    @Test func ticksAdaptToZoomWhilePanning() {
        // Zooming in refines the step; panning only shifts the ticks.
        let wide = GridTicks.priceAxis(min: 0, max: 1000, targetCount: 5)
        let narrow = GridTicks.priceAxis(min: 400, max: 500, targetCount: 5)
        #expect(narrow.step < wide.step)
        let a = GridTicks.priceAxis(min: 100, max: 200, targetCount: 5)
        let b = GridTicks.priceAxis(min: 133, max: 233, targetCount: 5)
        #expect(a.step == b.step)
        for axis in [wide, narrow, a, b] {
            #expect(axis.ticks.count >= 2 && axis.ticks.count <= 12)
            #expect(axis.ticks.map(\.value) == axis.ticks.map(\.value).sorted())
        }
    }

    @Test func minuteCandlesGetQuarterHourTicks() throws {
        let data = candles(count: 600, interval: 60)
        let axis = try #require(GridTicks.timeAxis(candles: data, lo: 100, hi: 240, widthPoints: 900, timeZone: utc))
        #expect(axis.step == 900)
        #expect(axis.ticks.count >= 8)
        for tick in axis.ticks {
            let seconds = tick.date.timeIntervalSince1970 - epoch2026
            #expect(seconds.truncatingRemainder(dividingBy: 900) == 0)
            // The tick sits at the center of the candle that opens at that time.
            #expect(abs(tick.index - (seconds / 60 + 0.5)) < 1e-9)
            #expect(tick.isMajor == (seconds.truncatingRemainder(dividingBy: 3600) == 0))
        }
        #expect(axis.ticks.first { $0.isMajor }?.label == "02:00" || axis.ticks.first { $0.isMajor } != nil)
        let hour = try #require(axis.ticks.first { $0.date.timeIntervalSince1970 - epoch2026 == 7200 })
        #expect(hour.label == "02:00" && hour.isMajor)
    }

    @Test func stepsGrowAsYouZoomOut() throws {
        let data = candles(count: 1500, interval: 60)
        var previous = 0.0
        for visible in [20.0, 40, 80, 160, 320, 640, 1280] {
            let axis = try #require(GridTicks.timeAxis(candles: data, lo: 0, hi: visible, widthPoints: 900, timeZone: utc))
            #expect(axis.step >= previous)
            #expect(axis.ticks.count <= Int(900 / 90) + 2)
            previous = axis.step
        }
        let wide = try #require(GridTicks.timeAxis(candles: data, lo: 0, hi: 600, widthPoints: 900, timeZone: utc))
        #expect(wide.step == 3600)
    }

    @Test func hourlyCandlesGetDailyTicksWithMonthMajors() throws {
        let data = candles(count: 400, interval: 3600)
        let axis = try #require(GridTicks.timeAxis(candles: data, lo: 0, hi: 200, widthPoints: 900, timeZone: utc))
        #expect(axis.step == 86400)
        #expect(axis.ticks.first?.label == "Jan 1")
        #expect(axis.ticks.dropFirst().first?.label == "Jan 2")
        #expect(abs(axis.ticks[1].index - 24.5) < 1e-9)
        #expect(axis.ticks.map(\.isMajor) == [true] + Array(repeating: false, count: axis.ticks.count - 1))
    }

    @Test func ticksFollowTheTimeZone() throws {
        let data = candles(count: 1500, interval: 60)
        let kl = TimeZone(identifier: "Asia/Kuala_Lumpur")!
        let axis = try #require(GridTicks.timeAxis(candles: data, lo: 0, hi: 600, widthPoints: 900, timeZone: kl))
        #expect(axis.step == 3600)
        let tick = try #require(axis.ticks.first { $0.date.timeIntervalSince1970 == epoch2026 + 3600 })
        #expect(tick.label == "09:00")
        #expect(GridTicks.timeAxis(candles: [], lo: 0, hi: 10, widthPoints: 500) == nil)
    }
}

@Suite struct GridGeometryTests {
    private func axes(size: CGSize = CGSize(width: 400, height: 200)) throws -> GridAxes {
        try #require(GridAxes.make(range: (94.5, 115.5), candles: candles(count: 200, interval: 60), lo: 20, hi: 80, size: size, timeZone: utc))
    }

    @Test func linesAreWholePixelRectangles() throws {
        let axes = try axes()
        let lines = GridGeometry.lines(axes: axes, effects: .standard, sizePx: [800, 400], scale: 2)
        #expect(!lines.isEmpty)
        for line in lines {
            for v in [line.rect.x, line.rect.y, line.rect.z, line.rect.w] { #expect(v == v.rounded()) }
            let thickness = line.dash.z > 0.5 ? line.rect.z - line.rect.x : line.rect.w - line.rect.y
            #expect(thickness == 1) // the default 0.5 pt is one pixel at 2x
        }
        let horizontal = lines.filter { $0.dash.z < 0.5 }.count
        #expect(horizontal == axes.price.ticks.count)
        #expect(lines.count - horizontal == axes.time?.ticks.count)
    }

    @Test func widthRoundsToPixelsAndDashesAreSized() throws {
        let axes = try axes()
        var effects = ChartEffects.standard
        effects.set(.float(2), "grid", "width")
        effects.set(.toggle(true), "grid", "dashed")
        effects.set(.float(3), "grid", "dashLength")
        let lines = GridGeometry.lines(axes: axes, effects: effects, sizePx: [800, 400], scale: 2)
        for line in lines {
            #expect((line.dash.z > 0.5 ? line.rect.z - line.rect.x : line.rect.w - line.rect.y) == 4)
            #expect(line.dash.y == 6 && line.dash.x == 12)
        }
        #expect(GridGeometry.lines(axes: axes, effects: .standard, sizePx: [800, 400], scale: 2).allSatisfy { $0.dash.x == 0 })
    }

    @Test func togglesAndOpacityControlLines() throws {
        let axes = try axes()
        var effects = ChartEffects.standard
        effects.set(.toggle(false), "grid", "vertical")
        #expect(GridGeometry.lines(axes: axes, effects: effects, sizePx: [800, 400], scale: 2).allSatisfy { $0.dash.z < 0.5 })
        effects.set(.toggle(false), "grid", "horizontal")
        #expect(GridGeometry.lines(axes: axes, effects: effects, sizePx: [800, 400], scale: 2).isEmpty)
        effects = .standard
        effects.setEnabled(false, "grid")
        #expect(GridGeometry.lines(axes: axes, effects: effects, sizePx: [800, 400], scale: 2).isEmpty)
        effects = .standard
        effects.set(.float(0), "grid", "opacity")
        #expect(GridGeometry.lines(axes: axes, effects: effects, sizePx: [800, 400], scale: 2).isEmpty)
    }

    @Test func majorLinesAreBrighterAndColorIsPremultiplied() throws {
        let axes = try axes()
        var effects = ChartEffects.standard
        effects.set(.color([1, 0.5, 0, 1]), "grid", "color")
        effects.set(.float(0.1), "grid", "opacity")
        effects.set(.float(0.5), "grid", "majorBoost")
        let lines = GridGeometry.lines(axes: axes, effects: effects, sizePx: [800, 400], scale: 2)
        let alphas = Set(lines.map(\.color.w))
        #expect(alphas.count == 2)
        #expect(abs(alphas.min()! - 0.1) < 1e-6 && abs(alphas.max()! - 0.25) < 1e-6)
        for line in lines { #expect(abs(line.color.y - line.color.w * 0.5) < 1e-6 && line.color.z == 0) }
    }

    @Test func linesLandOnTheSamePixelsAsValues() throws {
        let axes = try axes()
        let tick = try #require(axes.price.ticks.first)
        let lines = GridGeometry.lines(axes: axes, effects: .standard, sizePx: [800, 400], scale: 2)
        let expected = Float((axes.yFraction(tick.value) * 400 - 0.5).rounded())
        #expect(lines.contains { $0.dash.z < 0.5 && $0.rect.y == expected })
    }
}

@MainActor
@Suite struct GridRenderingTests {
    @Test func gridIsDrawnBeneathTheSeries() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = candles(count: 120, interval: 60)
        renderer.viewport = ChartViewport(visibleCount: 60)
        var effects = ChartEffects.standard
        effects.set(.float(0.6), "grid", "opacity")
        effects.setEnabled(false, "grid")
        effects.setEnabled(false, "live")
        renderer.effects = effects
        let off = try ChartRendererTests.pixels(try #require(renderer.snapshot(width: 600, height: 300)))
        effects.setEnabled(true, "grid")
        renderer.effects = effects
        let on = try ChartRendererTests.pixels(try #require(renderer.snapshot(width: 600, height: 300)))

        var changed = 0
        for i in stride(from: 0, to: on.count, by: 4) where on[i] != off[i] || on[i + 1] != off[i + 1] || on[i + 2] != off[i + 2] {
            changed += 1
        }
        #expect(changed > 1_500)
        // Candles are opaque and drawn after the grid, so their pixels don't change.
        let candlePixels: (Int, Int, Int) -> Bool = { r, g, _ in g > 150 && r < 100 }
        #expect(ChartRendererTests.count(on, where: candlePixels) == ChartRendererTests.count(off, where: candlePixels))
    }
}
