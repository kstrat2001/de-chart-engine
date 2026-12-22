import CoreGraphics
import Testing
@testable import DEChartEngine

@Suite("Price-line label placement")
struct PriceLineLabelLayoutTests {
    typealias Item = PriceLineLabelLayout.Item

    @Test("labels that don't overlap stay on their price")
    func noOverlapKeepsAnchors() {
        let items = [Item(id: "a", anchorY: 50, height: 16), Item(id: "b", anchorY: 120, height: 16)]
        let placed = PriceLineLabelLayout.stack(items, gap: 3, bounds: 0...400)
        #expect(placed.map(\.centerY) == [50, 120])
        #expect(placed.allSatisfy { !$0.isMoved })
    }

    @Test("overlapping labels stack in price order with the gap")
    func overlapStacks() {
        // Higher price is higher on screen (smaller y).
        let items = [Item(id: "short", anchorY: 102, height: 16, price: 90),
                     Item(id: "sell", anchorY: 100, height: 16, price: 100)]
        let placed = PriceLineLabelLayout.stack(items, gap: 3, bounds: 0...400)
        #expect(placed.map(\.id) == ["sell", "short"])
        #expect(placed[0].centerY == 100)
        #expect(abs(placed[1].centerY - 119) < 1e-9)
        #expect(placed[1].isMoved)
    }

    @Test("a stack pushed past the bottom shifts up")
    func bottomOverflowShiftsUp() {
        let items = [Item(id: "a", anchorY: 395, height: 16), Item(id: "b", anchorY: 396, height: 16)]
        let placed = PriceLineLabelLayout.stack(items, gap: 3, bounds: 0...400)
        #expect(abs((placed[1].centerY + 8) - 400) < 1e-9)
        #expect(abs(placed[1].centerY - placed[0].centerY - 19) < 1e-9)
    }

    @Test("axis pill colliding with the live pill moves to the nearest free slot on its side")
    func axisPillMovesAwayFromLive() {
        let live = PriceLineLabelLayout.Obstacle(centerY: 200, height: 16)
        let above = Item(id: "above", anchorY: 194, height: 16)
        let below = Item(id: "below", anchorY: 206, height: 16)
        let placed = PriceLineLabelLayout.placeAvoiding([above, below], obstacles: [live], gap: 3, bounds: 0...400)
        let a = placed.first { $0.id == "above" }!
        let b = placed.first { $0.id == "below" }!
        #expect(abs(a.centerY - (200 - 8 - 3 - 8)) < 1e-9)
        #expect(abs(b.centerY - (200 + 8 + 3 + 8)) < 1e-9)
    }

    @Test("axis pill clear of the live pill stays put")
    func axisPillStays() {
        let live = PriceLineLabelLayout.Obstacle(centerY: 200, height: 16)
        let placed = PriceLineLabelLayout.placeAvoiding([Item(id: "p", anchorY: 100, height: 16)], obstacles: [live], gap: 3, bounds: 0...400)
        #expect(placed[0].centerY == 100)
    }

    @Test("two axis pills never share a slot")
    func axisPillsDoNotOverlap() {
        let live = PriceLineLabelLayout.Obstacle(centerY: 200, height: 16)
        let items = [Item(id: "a", anchorY: 196, height: 16), Item(id: "b", anchorY: 190, height: 16)]
        let placed = PriceLineLabelLayout.placeAvoiding(items, obstacles: [live], gap: 3, bounds: 0...400)
        let ys = placed.map(\.centerY).sorted()
        #expect(ys[1] - ys[0] >= 19 - 1e-9)
        for y in ys { #expect(y + 8 <= 192 + 1e-9 || y - 8 >= 208 - 1e-9) }
    }
}
