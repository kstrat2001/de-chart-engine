import CoreGraphics
import Foundation
import Testing
@testable import DEChartEngine

@MainActor
@Suite struct CandleRendererTests {
    @Test func rendersUpAndDownCandlesOffscreen() throws {
        let renderer = CandleRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        // Alternating up/down candles on a gentle trend.
        renderer.candles = (0..<40).map { i in
            let base = 100.0 + Double(i)
            let up = i.isMultiple(of: 2)
            return ChartCandle(time: Date(timeIntervalSince1970: Double(i) * 60),
                               open: up ? base : base + 2, high: base + 3, low: base - 1, close: up ? base + 2 : base)
        }
        renderer.viewport = ChartViewport(visibleCount: 45)
        let image = try #require(renderer.snapshot(width: 400, height: 200))

        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var greenish = 0, reddish = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i]), g = Int(pixels[i + 1])
            if g > 150 && r < 100 { greenish += 1 }
            if r > 180 && g < 120 { reddish += 1 }
        }
        #expect(greenish > 200)
        #expect(reddish > 200)
    }
}
