import CoreGraphics
import simd
import Testing
@testable import DEChartEngine

@Suite("ChartPriceLine layout")
struct PriceLineTests {
    private let green = SIMD4<Float>(0.15, 0.78, 0.52, 0.9)
    private let amber = SIMD4<Float>(0.95, 0.65, 0.15, 0.9)

    @Test("yFraction maps min to 0, max to 1, midpoint to 0.5")
    func yFractionMapping() {
        #expect(ChartPriceLineLayout.yFraction(for: 100, min: 100, max: 200) == 0.0)
        #expect(ChartPriceLineLayout.yFraction(for: 200, min: 100, max: 200) == 1.0)
        #expect(ChartPriceLineLayout.yFraction(for: 150, min: 100, max: 200) == 0.5)
    }

    @Test("yFraction rejects non-finite inputs and invalid ranges")
    func yFractionGuards() {
        #expect(ChartPriceLineLayout.yFraction(for: .nan, min: 100, max: 200) == nil)
        #expect(ChartPriceLineLayout.yFraction(for: .infinity, min: 100, max: 200) == nil)
        #expect(ChartPriceLineLayout.yFraction(for: 150, min: 200, max: 100) == nil)
        #expect(ChartPriceLineLayout.yFraction(for: 150, min: 100, max: 100) == nil)
    }

    @Test("visibleLines projects in-range lines and excludes off-screen lines")
    func visibleLinesProjection() {
        let lines = [
            ChartPriceLine(id: "entry", price: 150, color: green, tag: "LONG 1.0"),
            ChartPriceLine(id: "liq", price: 100, color: amber, dashPattern: [5, 4], priceLabel: "LIQ $100"),
            ChartPriceLine(id: "above", price: 250, color: green),
            ChartPriceLine(id: "below", price: 50, color: amber),
            ChartPriceLine(id: "nan", price: .nan, color: green),
        ]

        let positioned = ChartPriceLineLayout.visibleLines(lines, min: 100, max: 200, height: 400)
        #expect(positioned.count == 2)
        #expect(positioned[0].line.id == "entry")
        #expect(abs(positioned[0].y - 200) < 1e-6)
        #expect(positioned[1].line.id == "liq")
        #expect(abs(positioned[1].y - 400) < 1e-6)
    }

    @Test("visibleLines returns empty for zero height or invalid range")
    func visibleLinesEmptyOnInvalidGeometry() {
        let line = ChartPriceLine(id: "entry", price: 150, color: green)
        #expect(ChartPriceLineLayout.visibleLines([line], min: 100, max: 200, height: 0).isEmpty)
        #expect(ChartPriceLineLayout.visibleLines([line], min: 200, max: 100, height: 400).isEmpty)
    }
}
