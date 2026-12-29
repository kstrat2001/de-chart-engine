import Foundation
import SwiftUI
import Testing
@testable import DEChartEngine

/// What the labels, the crosshair and VoiceOver say.
@MainActor @Suite struct DepthLabelTests {
    private func ladder(_ mid: Double, count: Int = 50) -> OrderBookSnapshot {
        DepthSample.book(bids: (1...count).map { (mid - Double($0), 1) }, asks: (1...count).map { (mid + Double($0), 1) })
    }

    // MARK: VoiceOver

    /// The value belongs to the book the view was given, whether or not a frame was drawn.
    @Test func voiceOverReadsTheBookItWasGiven() {
        #expect(DepthChartView(book: ladder(1_000)).spokenValue == "Mid price 1,000.0, spread 2. Bids 50.00, asks 50.00.")
        #expect(DepthChartView(book: ladder(5_000)).spokenValue.hasPrefix("Mid price 5,000.0,"))
        #expect(DepthChartView(book: nil).spokenValue == "No data")
        #expect(DepthChartView(book: DepthSample.book(bids: [], asks: [])).spokenValue == "No orders")
    }

    @Test func voiceOverDescribesEachBookOnce() {
        let spoken = DepthSpokenValue()
        #expect(spoken.text(for: nil) == "No data")
        let first = spoken.text(for: ladder(1_000))
        for _ in 0..<5 { #expect(spoken.text(for: ladder(1_000)) == first) }
        #expect(spoken.descriptions == 1)
        #expect(spoken.text(for: ladder(5_000)) != first)
        #expect(spoken.text(for: nil) == "No data" && spoken.descriptions == 3)
    }

    // MARK: Crosshair

    /// While the view follows a moved mid, the crosshair's price is the axis' price at the pointer, and what it reads is the
    /// newest book at that price.
    @Test func theCrosshairAgreesWithTheAxisWhileTheMidMoves() throws {
        for moved in [1_030.0, 975] {
            var scene = DepthScene()
            DepthSceneTests.advance(&scene, 0, DepthSceneTests.inputs(ladder(1_000), id: 1))
            var farthest = 0.0
            for i in 1...40 {
                DepthSceneTests.advance(&scene, Double(i) * 0.05, DepthSceneTests.inputs(ladder(moved), id: 2))
                let frame = try #require(scene.frame), book = try #require(frame.book)
                farthest = max(farthest, abs(frame.center - moved))
                for x in [0.05, 0.3, 0.49, 0.5, 0.52, 0.7, 0.95] {
                    let reading = try #require(DepthReading(x: x, frame: frame))
                    let mine = reading.isOnBid ? reading.bid : reading.ask
                    #expect(abs(mine.price - frame.price(atX: x)) < 1e-9 && abs(mine.x - x) < 1e-9)
                    #expect(reading.isOnBid == (frame.price(atX: x) < moved))
                    #expect(mine.y == frame.yFraction((reading.isOnBid ? frame.bids : frame.asks).drawnCumulative(at: mine.price, progress: frame.progress)))
                    // The other side is as far from the mid price.
                    #expect(abs((reading.ask.price - moved) - (moved - reading.bid.price)) < 1e-9)
                    #expect(reading.bid.size == book.bids.cumulative(at: reading.bid.price) && reading.ask.size == book.asks.cumulative(at: reading.ask.price))
                    let up = try #require(reading.ask.fraction), down = try #require(reading.bid.fraction)
                    #expect(up >= 0 && abs(up - (reading.ask.price - moved) / moved) < 1e-12 && up == -down)
                }
            }
            #expect(farthest > 10 && scene.isAtRest)
        }
    }

    /// The mirrored side may lie outside the view while it follows; it then has no price pill at the edge.
    @Test func aSideOutsideTheViewIsNotMarked() throws {
        func pillPixels(_ frame: DepthFrame) throws -> (left: Int, right: Int) {
            let size = CGSize(width: 600, height: 300)
            let overlay = DepthOverlay(frame: frame, style: DepthChartStyle(), size: size, pointer: CGPoint(x: 30, y: 100))
            let image = try DepthRendererTests.Pixels(try #require(ImageRenderer(content: overlay.frame(width: 600, height: 300).background(.black)).cgImage))
            var count = (left: 0, right: 0)
            // The pills are bluish, everything else down there is gray.
            for y in 281..<298 { for x in 0..<600 where image[x, y].b > image[x, y].r + 10 { if x < 300 { count.left += 1 } else { count.right += 1 } } }
            return count
        }
        var scene = DepthScene()
        DepthSceneTests.advance(&scene, 0, DepthSceneTests.inputs(ladder(1_000), id: 1))
        let still = try pillPixels(try #require(scene.frame))
        #expect(still.left > 200 && still.right > 200)
        DepthSceneTests.advance(&scene, 0.02, DepthSceneTests.inputs(ladder(1_030), id: 2))
        let frame = try #require(scene.frame)
        #expect(try #require(DepthReading(x: 0.05, frame: frame)).ask.x > 1)
        let moving = try pillPixels(frame)
        #expect(moving.left > 200 && moving.right == 0)
    }

    // MARK: Numbers

    @Test func finePricesKeepTheirDigits() throws {
        func labels(_ bid: Double, _ ask: Double) throws -> (digits: Int, spread: String) {
            let book = DepthBook(DepthSample.book(bids: [(bid, 5)], asks: [(ask, 5)]))
            return (book.priceDigits, DepthFormat.spread(try #require(book.spread), digits: book.priceDigits))
        }
        #expect(try labels(0.0000012345, 0.0000012346) == (10, "0.0000000001"))
        #expect(try labels(0.012345678, 0.012345679) == (9, "0.000000001"))
        #expect(try labels(0.3, 0.300000001) == (9, "0.000000001"))
        #expect(try labels(0.00000000012, 0.00000000013) == (11, "0.00000000001"))
        #expect(try labels(0.00001234, 0.00001235) == (8, "0.00000001"))
        #expect(try labels(47_012, 47_012.5) == (1, "0.5"))
        #expect(try labels(0.1 + 0.2, 0.7) == (1, "0.4"))
        #expect(try labels(100.5, 100) == (1, "-0.5"))
        // Not decimal prices at all: no endless digits, yet the spread is not zero.
        let odd = try labels(100 / 3.0, 100 / 3.0 + 1.234e-10)
        #expect(odd.digits == 8 && odd.spread.hasPrefix("0.000000000123"))
        // VoiceOver uses the same numbers.
        #expect(DepthBook(DepthSample.book(bids: [(0.0000012345, 5)], asks: [(0.0000012347, 5)])).summary
            == "Mid price 0.00000123460, spread 0.0000000002. Bids 5.00, asks 5.00.")
    }

    @Test func smallSizesKeepTheirDigits() {
        #expect(DepthFormat.size(0.00004) == "0.0000400")
        #expect(DepthFormat.size(0.0012) == "0.00120")
        #expect(DepthFormat.size(0.05) == "0.0500" && DepthFormat.size(0.5) == "0.5000")
        #expect(DepthFormat.size(4.2e-12) == "4.2E-12")
        #expect(DepthFormat.size(0) == "0" && DepthFormat.size(12.346) == "12.35" && DepthFormat.size(25_000) == "25.00K")
        #expect(DepthFormat.sizeTick(0.00004, step: 0.00001, largest: 0.00005) == "0.00004")
        #expect(DepthFormat.sizeTick(4e-10, step: 1e-10, largest: 5e-10) == "0.0000000004")
        #expect(DepthFormat.percent(3.3e-9) == "+0.00000033%")
        #expect(DepthFormat.percent(0.000021) == "+0.0021%" && DepthFormat.percent(0) == "+0.0000%")
    }

    /// Price labels of the axis never repeat, however fine the prices are.
    @Test func axisPricesDiffer() throws {
        for (mid, tick) in [(0.0000012345, 1e-10), (0.012345678, 1e-9), (0.3, 1e-9), (47_012, 0.5)] {
            var scene = DepthScene()
            let book = DepthSample.book(bids: (1...20).map { (mid - Double($0) * tick, 1) }, asks: (1...20).map { (mid + Double($0) * tick, 1) })
            DepthSceneTests.advance(&scene, nil, DepthSceneTests.inputs(book))
            let axis = try #require(scene.frame).priceAxis(width: 900, digits: DepthBook(book).priceDigits)
            let texts = axis.ticks.map { DepthFormat.price($0.value, digits: axis.fractionDigits) }
            #expect(texts.count > 2 && Set(texts).count == texts.count, "\(texts)")
        }
    }
}
