import CoreGraphics
import Foundation
import Testing
import simd
@testable import DEChartEngine

@MainActor
@Suite struct VolumeRenderingTests {
    /// Candles placed in the upper half of the price range so the bottom volume strip is cleanly isolated.
    static func makeCandles(count: Int = 30, volumes: [Double]? = nil) -> [ChartCandle] {
        (0..<count).map { i in
            let up = i.isMultiple(of: 2)
            let vol = volumes.map { $0[i] } ?? Double((i % 5) + 1) * 100
            return ChartCandle(
                time: Date(timeIntervalSince1970: Double(i) * 60),
                open: up ? 180 : 190,
                high: 195,
                low: 175,
                close: up ? 190 : 180,
                volume: vol
            )
        }
    }

    static func pixels(_ image: CGImage) throws -> [UInt8] {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    /// Counts non-background pixels in the bottom `bottomRows` rows of an image (origin top-left in CGContext).
    static func countBottomBand(_ pixels: [UInt8], width: Int, height: Int, bottomRows: Int,
                                where predicate: (Int, Int, Int) -> Bool) -> Int {
        let startY = max(0, height - bottomRows)
        var hits = 0
        for y in startY..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                if predicate(Int(pixels[o]), Int(pixels[o + 1]), Int(pixels[o + 2])) { hits += 1 }
            }
        }
        return hits
    }

    @Test func volumeUniformLayoutFitsHeader() {
        #expect(MemoryLayout<ChartUniforms>.size <= ChartRenderCore.lineUniformsOffset)
        #expect(ChartRenderCore.lineUniformsOffset + MemoryLayout<LineUniforms>.size <= ChartRenderCore.headerSize)
    }

    @Test func rendersBottomVolumeHistogramAndRespectsToggles() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = Self.makeCandles(count: 30)
        renderer.viewport = ChartViewport(visibleCount: 35)
        var effects = ChartEffects.standard
        effects.setEnabled(false, "grid")
        effects.setEnabled(false, "live")
        effects.set(.float(0.25), "volume", "height")
        effects.set(.float(0.8), "volume", "opacity")
        renderer.effects = effects

        // Enabled: bottom 20px strip contains both bullish (green) and bearish (red) volume bars.
        let withVol = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let greenWith = Self.countBottomBand(withVol, width: 400, height: 200, bottomRows: 10) { r, g, _ in g > 100 && g > r + 40 }
        let redWith = Self.countBottomBand(withVol, width: 400, height: 200, bottomRows: 10) { r, g, _ in r > 120 && r > g + 40 }
        #expect(greenWith > 200)
        #expect(redWith > 200)

        // Disabled via effect toggle: bottom strip is clear background.
        effects.setEnabled(false, "volume")
        renderer.effects = effects
        let offEffect = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let greenOff1 = Self.countBottomBand(offEffect, width: 400, height: 200, bottomRows: 10) { r, g, _ in g > 100 && g > r + 40 }
        let redOff1 = Self.countBottomBand(offEffect, width: 400, height: 200, bottomRows: 10) { r, g, _ in r > 120 && r > g + 40 }
        #expect(greenOff1 == 0 && redOff1 == 0)

        // Re-enable effect, disable via style.volume.enabled: also clear.
        effects.setEnabled(true, "volume")
        renderer.effects = effects
        renderer.style.volume.enabled = false
        let offStyle = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let greenOff2 = Self.countBottomBand(offStyle, width: 400, height: 200, bottomRows: 10) { r, g, _ in g > 100 && g > r + 40 }
        #expect(greenOff2 == 0)
    }

    @Test func volumeRendersInLineModeWhenEnabled() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady)
        renderer.candles = Self.makeCandles(count: 30)
        renderer.series = .line
        renderer.viewport = ChartViewport(visibleCount: 35)
        var effects = ChartEffects.standard
        effects.setEnabled(false, "grid")
        effects.setEnabled(false, "live")
        effects.set(.toggle(false), "line", "fill")
        effects.set(.float(0.8), "volume", "opacity")
        renderer.effects = effects

        let px = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let green = Self.countBottomBand(px, width: 400, height: 200, bottomRows: 10) { r, g, _ in g > 100 && g > r + 40 }
        let red = Self.countBottomBand(px, width: 400, height: 200, bottomRows: 10) { r, g, _ in r > 120 && r > g + 40 }
        #expect(green > 400)
        #expect(red > 400)
    }

    @Test func volumeAutoScalesToVisibleMaxAndUpdatesLive() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady)
        // 30 candles with uniform volume 100, then one huge spike at index 30.
        var candles = Self.makeCandles(count: 30, volumes: Array(repeating: 100, count: 30))
        renderer.candles = candles
        renderer.series = .line
        renderer.viewport = ChartViewport(visibleCount: 35)
        var effects = ChartEffects.standard
        effects.setEnabled(false, "grid")
        effects.setEnabled(false, "live")
        effects.setEnabled(false, "glow")
        effects.set(.toggle(false), "line", "fill")
        effects.set(.float(0.30), "volume", "height")
        effects.set(.float(0.9), "volume", "opacity")
        renderer.effects = effects

        let uniformPx = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        // At 0.30 heightFraction on 200px height, uniform bars fill ~60px high from the bottom.
        let uniformLit = Self.countBottomBand(uniformPx, width: 400, height: 200, bottomRows: 55) { r, g, _ in r > 120 && r > g + 40 }

        // Now spike the last candle's volume by 10x (simulating a live volume surge).
        candles[candles.count - 2].volume = 1_000
        renderer.candles = candles
        let spikedPx = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let spikedLit = Self.countBottomBand(spikedPx, width: 400, height: 200, bottomRows: 55) { r, g, _ in r > 120 && r > g + 40 }

        // All earlier bars shrank to 1/10th height, so total lit volume pixels drop sharply.
        #expect(spikedLit < uniformLit / 3)
    }

    @Test func volumeCustomColorsOverrideCandleColors() throws {
        let renderer = ChartRenderer()
        try #require(renderer.isReady)
        renderer.candles = Self.makeCandles(count: 20)
        renderer.viewport = ChartViewport(visibleCount: 25)
        var effects = ChartEffects.standard
        effects.setEnabled(false, "grid")
        effects.setEnabled(false, "live")
        renderer.effects = effects
        renderer.style.volume.opacity = 0.9
        renderer.style.volume.upColor = [0.1, 0.2, 1.0, 1.0]
        renderer.style.volume.downColor = [0.1, 0.2, 1.0, 1.0]

        let px = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let blue = Self.countBottomBand(px, width: 400, height: 200, bottomRows: 10) { r, g, b in b > 150 && r < 60 && g < 80 }
        #expect(blue > 400)
    }
}

@Suite struct VolumeRangeAndEffectsTests {
    @Test func volumeRangeIndexTracksVisibleMaxAndTailUpdates() {
        var volumes: [Double] = [10, 50, 25, 100, 40, .nan, -5, 80]
        var index = RangeIndex()
        index.update(count: volumes.count, from: 0, low: { _ in 0 }, high: {
            let v = volumes[$0]
            return v.isFinite ? max(0, v) : .nan
        })
        #expect(index.query(0, 3)?.max == 50)
        #expect(index.query(0, 5)?.max == 100)
        #expect(index.query(5, 8)?.max == 80)

        // Update live tail
        volumes[7] = 250
        index.update(count: volumes.count, from: 7, low: { _ in 0 }, high: { max(0, volumes[$0]) })
        #expect(index.query(5, 8)?.max == 250)
        #expect(index.query(0, 5)?.max == 100)

        // Append new candle
        volumes.append(500)
        index.update(count: volumes.count, from: 8, low: { _ in 0 }, high: { max(0, volumes[$0]) })
        #expect(index.query(0, 9)?.max == 500)
    }

    @Test func volumeAndCrosshairRoundTripInPresets() throws {
        var effects = ChartEffects.standard
        effects.set(.float(0.28), "volume", "height")
        effects.set(.float(0.55), "volume", "opacity")
        effects.setEnabled(false, "crosshair")
        effects.set(.toggle(false), "crosshair", "readout")
        let preset = ChartPreset(name: "VolCross", series: .candles, effects: effects)
        let data = try preset.jsonData()
        let decoded = try ChartPreset(jsonData: data)
        #expect(decoded == preset)
        #expect(abs(decoded.effects.float("volume", "height") - 0.28) < 1e-6)
        #expect(abs(decoded.effects.float("volume", "opacity") - 0.55) < 1e-6)
        #expect(!decoded.effects.isEnabled("crosshair"))
        #expect(!decoded.effects.bool("crosshair", "readout"))
    }
}

@Suite struct ChartCrosshairTests {
    static let sampleCandles: [ChartCandle] = (0..<20).map { (i: Int) -> ChartCandle in
        let d = Double(i)
        return ChartCandle(
            time: Date(timeIntervalSince1970: 1_700_000_000 + d * 60),
            open: 100 + d,
            high: 105 + d,
            low: 95 + d,
            close: 102 + d,
            volume: (d + 1) * 150
        )
    }

    @Test func hitTestSnapsToNearestCandleAndMapsPrice() throws {
        // Viewport showing exact indices 0..<20
        let viewport = ChartViewport(visibleCount: 20, rightEdge: 20)
        let size = CGSize(width: 200, height: 100)
        let range = (min: 100.0, max: 200.0)

        // Candle 5 center is at x = (5.5 / 20) * 200 = 55; y = 25 (from top) -> yFraction = 0.75 -> price = 175
        let pt = try #require(ChartCrosshair.hitTest(
            location: CGPoint(x: 56, y: 25),
            size: size,
            candles: Self.sampleCandles,
            viewport: viewport,
            priceRange: range
        ))
        #expect(pt.candleIndex == 5)
        #expect(pt.candle == Self.sampleCandles[5])
        #expect(abs(pt.snappedXFraction - 5.5 / 20.0) < 1e-9)
        #expect(abs(pt.yFraction - 0.75) < 1e-9)
        #expect(abs(pt.price - 175.0) < 1e-9)
        #expect(pt.isUp)
        #expect(abs(pt.change - 2.0) < 1e-9)
    }

    @Test func hitTestClampsInRightPaddingAndRejectsInvalidInputs() throws {
        // Following latest: rightEdge = 20 + 8 = 28, visibleCount = 20 -> lo = 8, hi = 28
        let viewport = ChartViewport(visibleCount: 20, rightEdge: nil)
        let size = CGSize(width: 200, height: 100)
        let range = (min: 100.0, max: 200.0)

        // Cursor far right in the empty padding clamps to the last candle (index 19).
        let right = try #require(ChartCrosshair.hitTest(
            location: CGPoint(x: 195, y: 50),
            size: size,
            candles: Self.sampleCandles,
            viewport: viewport,
            priceRange: range
        ))
        #expect(right.candleIndex == 19)

        // Out-of-bounds, empty candles, zero size, degenerate range all return nil.
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: -1, y: 50), size: size, candles: Self.sampleCandles, viewport: viewport, priceRange: range) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: 50, y: 101), size: size, candles: Self.sampleCandles, viewport: viewport, priceRange: range) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: 50, y: 50), size: size, candles: [], viewport: viewport, priceRange: range) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: 50, y: 50), size: .zero, candles: Self.sampleCandles, viewport: viewport, priceRange: range) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: 50, y: 50), size: size, candles: Self.sampleCandles, viewport: viewport, priceRange: (100, 100)) == nil)
    }

    @Test func formattingHelpersProduceCompactReadableOutput() {
        #expect(ChartCrosshair.formatVolume(0) == "0")
        #expect(ChartCrosshair.formatVolume(0.0425) == "0.0425")
        #expect(ChartCrosshair.formatVolume(4.5) == "4.50")
        #expect(ChartCrosshair.formatVolume(823.4) == "823.4")
        #expect(ChartCrosshair.formatVolume(45_200) == "45.20K")
        #expect(ChartCrosshair.formatVolume(1_240_000) == "1.24M")
        #expect(ChartCrosshair.formatVolume(2_500_000_000) == "2.50B")
        #expect(ChartCrosshair.formatVolume(.nan) == "—")
        #expect(ChartCrosshair.formatVolume(-10) == "—")

        let up = ChartCrosshair.formatChange(open: 100, close: 105, span: 50)
        #expect(up.isUp)
        #expect(up.delta.hasPrefix("+"))
        #expect(up.percent == "+5.00%")

        let down = ChartCrosshair.formatChange(open: 100, close: 95, span: 50)
        #expect(!down.isUp)
        #expect(down.delta.hasPrefix("-"))
        #expect(down.percent == "-5.00%")

        let zeroOpen = ChartCrosshair.formatChange(open: 0, close: 0, span: 10)
        #expect(zeroOpen.isUp)
        #expect(zeroOpen.percent == "+0.00%")

        #expect(!ChartCrosshair.formatTime(Date(timeIntervalSince1970: 1_700_000_000), visibleSpan: 3600).isEmpty)
        #expect(!ChartCrosshair.formatTime(Date(timeIntervalSince1970: 1_700_000_000), visibleSpan: 86_400 * 10).isEmpty)
    }

    @Test func hitTestAndFormattingRejectNonFiniteInputs() {
        let size = CGSize(width: 400, height: 200)
        let viewport = ChartViewport(visibleCount: 4, rightEdge: 4)
        let range = (min: 95.0, max: 115.0)

        #expect(ChartCrosshair.hitTest(location: CGPoint(x: Double.nan, y: 50), size: size, candles: Self.sampleCandles, viewport: viewport, priceRange: range) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: Double.infinity, y: 50), size: size, candles: Self.sampleCandles, viewport: viewport, priceRange: range) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: 50, y: 50), size: CGSize(width: Double.infinity, height: 200), candles: Self.sampleCandles, viewport: viewport, priceRange: range) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: 50, y: 50), size: size, candles: Self.sampleCandles, viewport: viewport, priceRange: (-Double.infinity, Double.infinity)) == nil)
        #expect(ChartCrosshair.hitTest(location: CGPoint(x: 50, y: 50), size: size, candles: Self.sampleCandles, viewport: viewport, priceRange: (Double.nan, 115.0)) == nil)

        let badChange = ChartCrosshair.formatChange(open: .nan, close: 100, span: 10)
        #expect(badChange.delta == "—")
        #expect(badChange.percent == "—")
        let infChange = ChartCrosshair.formatChange(open: 100, close: .infinity, span: 10)
        #expect(infChange.delta == "—")
        #expect(infChange.percent == "—")
    }
}
