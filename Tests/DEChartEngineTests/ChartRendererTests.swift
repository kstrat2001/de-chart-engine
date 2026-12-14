import CoreGraphics
import Foundation
import Testing
@testable import DEChartEngine

@MainActor
@Suite struct ChartRendererTests {
    /// Alternating up/down candles on a gentle trend.
    static let candles: [ChartCandle] = (0..<40).map { i in
        let base = 100.0 + Double(i)
        let up = i.isMultiple(of: 2)
        return ChartCandle(time: Date(timeIntervalSince1970: Double(i) * 60),
                           open: up ? base : base + 2, high: base + 3, low: base - 1, close: up ? base + 2 : base)
    }

    static func pixels(_ image: CGImage) throws -> [UInt8] {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    static func count(_ pixels: [UInt8], where predicate: (Int, Int, Int) -> Bool) -> Int {
        stride(from: 0, to: pixels.count, by: 4).filter { predicate(Int(pixels[$0]), Int(pixels[$0 + 1]), Int(pixels[$0 + 2])) }.count
    }

    func makeRenderer() throws -> ChartRenderer {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = Self.candles
        renderer.viewport = ChartViewport(visibleCount: 45)
        return renderer
    }

    @Test func rendersUpAndDownCandlesOffscreen() throws {
        let renderer = try makeRenderer()
        let pixels = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        #expect(Self.count(pixels) { r, g, _ in g > 150 && r < 100 } > 200)
        #expect(Self.count(pixels) { r, g, _ in r > 180 && g < 120 } > 200)
    }

    @Test func rendersLineWithGlowAndFill() throws {
        let renderer = try makeRenderer()
        renderer.series = .line
        var effects = ChartEffects.standard
        effects.set(.color([1, 1, 0, 1]), "line", "color")     // yellow core
        effects.set(.color([0, 0, 1, 1]), "glow", "color")     // blue glow
        effects.set(.float(1.5), "glow", "intensity")
        effects.setEnabled(false, "live")                       // its price line is drawn in the candle colors
        renderer.effects = effects
        let lit = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        let core = Self.count(lit) { r, g, b in r > 200 && g > 200 }
        let glow = Self.count(lit) { r, g, b in b > 120 && r < 90 }
        #expect(core > 300)
        #expect(glow > 1_000)
        // No candle colors when only the line is shown.
        #expect(Self.count(lit) { r, g, _ in r > 180 && g < 120 } == 0)

        effects.setEnabled(false, "glow")
        renderer.effects = effects
        let plain = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        #expect(Self.count(plain) { r, g, b in b > 120 && r < 90 } < glow / 4)
    }

    @Test func overlaysLineOnCandles() throws {
        let renderer = try makeRenderer()
        renderer.series = .candlesAndLine
        var effects = ChartEffects.standard
        effects.set(.color([1, 1, 1, 1]), "line", "color")
        effects.setEnabled(false, "glow")
        effects.set(.toggle(false), "line", "fill")
        renderer.effects = effects
        let pixels = try Self.pixels(try #require(renderer.snapshot(width: 400, height: 200)))
        #expect(Self.count(pixels) { r, g, _ in g > 150 && r < 100 } > 100)        // candles
        #expect(Self.count(pixels) { r, g, b in r > 230 && g > 230 && b > 230 } > 200) // white line
    }
}
