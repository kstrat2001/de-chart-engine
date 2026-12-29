import Foundation
import Testing
@testable import DEChartEngine

@Suite struct DepthBookTests {
    @Test func sumsOutwardFromTheBestPrice() {
        let book = DepthBook(DepthSample.book(bids: [(99, 1), (98, 2), (97, 4)], asks: [(101, 3), (103, 5)]))
        #expect(book.bids.cumulative == [1, 3, 7])
        #expect(book.asks.cumulative == [3, 8])
        #expect(book.mid == 100 && book.spread == 2)
        // A step function: the size at a price includes the level resting there, and stays flat until the next one.
        #expect(book.bids.cumulative(at: 99.5) == 0)
        #expect(book.bids.cumulative(at: 98) == 3)
        #expect(book.bids.cumulative(at: 97.01) == 3)
        #expect(book.bids.cumulative(at: 0) == 7)
        #expect(book.asks.cumulative(at: 101) == 3)
        #expect(book.asks.cumulative(at: 102.9) == 3)
    }

    @Test func sortsMergesAndDropsBadLevels() {
        let bad: [(Double, Double)] = [(.nan, 1), (100, .nan), (.infinity, 1), (98.5, .infinity), (98.7, 0), (98.8, -3), (1e300, 1)]
        let clean = DepthBook(DepthSample.book(bids: [(99, 1), (98, 5)], asks: [(101, 3), (102, 4)]))
        let messy = DepthBook(DepthSample.book(bids: [(98, 2)] + bad + [(99, 1), (98, 3)], asks: bad + [(102, 4), (101, 3)]))
        #expect(messy == clean)
        #expect(clean.asks.prices == [101, 102])
    }

    @Test func oneSidedCrossedAndEmptyBooks() {
        let bidsOnly = DepthBook(DepthSample.book(bids: [(99, 1), (98, 5)], asks: []))
        #expect(bidsOnly.mid == 99 && bidsOnly.spread == nil && bidsOnly.fittedDistance >= 1)
        let crossed = DepthBook(DepthSample.book(bids: [(101, 1)], asks: [(99, 1)]))
        #expect(crossed.mid == 100 && crossed.spread == -2 && crossed.fittedDistance > 1)
        let empty = DepthBook(DepthSample.book(bids: [], asks: [(5, .nan)]))
        #expect(empty.mid == nil && empty.spread == nil && empty.summary == "No orders")
        let single = DepthBook(DepthSample.book(bids: [(100, 1)], asks: []))
        #expect(single.fittedDistance > 0)
    }

    @Test func fitsTheBookAndIgnoresFarOutliers() {
        let bids = (0..<20).map { (99.0 - Double($0), 1.0) }, asks = (0..<20).map { (101.0 + Double($0), 1.0) }
        #expect(abs(DepthBook(DepthSample.book(bids: bids, asks: asks)).fittedDistance - 20 * 1.02) < 1e-9)
        // Orders at $1 and at ten times the price must not flatten the book.
        let far = DepthBook(DepthSample.book(bids: bids + [(1, 1)], asks: asks + [(1000, 1)]))
        #expect(far.fittedDistance < 60)
        // A side that ends early leaves the longer one at least half visible.
        let short = DepthBook(DepthSample.book(bids: [(99, 1)], asks: asks))
        #expect(abs(short.fittedDistance - 10 * 1.02) < 1e-9)
    }

    @Test func labels() {
        #expect(DepthBook(DepthSample.book(bids: [(0.12345, 1)], asks: [(0.12346, 1)])).priceDigits == 5)
        #expect(DepthBook(DepthSample.book(bids: [(47_012, 1)], asks: [(47_012.5, 1)])).priceDigits == 1)
        #expect(DepthFormat.percent(-0.00732) == "−0.732%")
        #expect(DepthFormat.percent(0.0000198) == "+0.0020%")
        // One unit for the whole axis, picked by its largest tick.
        #expect(DepthFormat.sizeTick(500, step: 500, largest: 10_000) == "0.5K")
        #expect(DepthFormat.sizeTick(8_000, step: 2_000, largest: 10_000) == "8K")
        #expect(DepthFormat.sizeTick(0.4, step: 0.2, largest: 1) == "0.4")
    }
}

@Suite struct DepthEasingTests {
    @Test func progressReachesExactlyOne() {
        #expect(DepthEasing.progress(elapsed: 0, duration: 0.15) == 0)
        #expect(DepthEasing.progress(elapsed: -1, duration: 0.15) == 0)
        #expect(DepthEasing.progress(elapsed: 0.15, duration: 0.15) == 1)
        #expect(DepthEasing.progress(elapsed: 0, duration: 0) == 1)
        let values = stride(from: 0.0, through: 0.15, by: 0.01).map { DepthEasing.progress(elapsed: $0, duration: 0.15) }
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 < $1 })
    }

    /// Blending the levels must equal blending the two step functions at any price.
    @Test func blendIsTheInterpolationOfBothCurves() {
        let a = DepthBook(DepthSample.realistic(levels: 40, salt: 1)), b = DepthBook(DepthSample.realistic(mid: 47_015.5, levels: 40, salt: 2))
        for (from, to) in [(a.bids, b.bids), (a.asks, b.asks)] {
            var blend = DepthBlend(settledOn: from)
            blend.retarget(to: to, progress: 1)
            for t in [0.0, 0.3, 1.0] {
                for price in stride(from: 46_950.0, through: 47_080, by: 0.5) {
                    let expected = from.cumulative(at: price) * (1 - t) + to.cumulative(at: price) * t
                    #expect(abs(blend.drawnCumulative(at: price, progress: t) - expected) < 1e-9)
                }
            }
        }
    }

    /// A book that arrives mid-move continues from the drawn curve, without a jump.
    @Test func interruptionsAreContinuous() {
        let books = (0..<6).map { DepthBook(DepthSample.realistic(mid: 47_012.5 + Double($0), levels: 30, salt: $0)) }
        var blend = DepthBlend(settledOn: books[0].bids)
        for next in books.dropFirst() {
            let before = blend
            blend.retarget(to: next.bids, progress: 0.4)
            for price in stride(from: 46_960.0, through: 47_020, by: 1) {
                let drawn = before.drawnCumulative(at: price, progress: 0.4)
                #expect(abs(blend.drawnCumulative(at: price, progress: 0) - drawn) < 1e-3 * next.bids.total)
            }
            // Always sorted outward and never decreasing, whatever is mixed.
            #expect(zip(blend.prices, blend.prices.dropFirst()).allSatisfy { $0 > $1 })
            #expect(zip(blend.cumulativeFrom, blend.cumulativeFrom.dropFirst()).allSatisfy { $0 <= $1 })
        }
    }

    /// The stale part of the picture is gone within the easing time however fast books arrive.
    @Test(arguments: [1.0, 8, 50, 500]) func oldLevelsLeaveWithinTheEasingTime(booksPerSecond: Double) {
        let duration = 0.15
        var blend = DepthBlend(settledOn: DepthSide(isBid: false, levels: [DepthSample.level(100, 10)]))
        var time = 0.0, last = 0.0
        blend.retarget(to: DepthSide(isBid: false, levels: [DepthSample.level(200, 10)]), progress: 1)
        while true {
            time += 1 / booksPerSecond
            if time > duration + 1e-9 { break }
            blend.retarget(to: DepthSide(isBid: false, levels: [DepthSample.level(200, 10 + time)]),
                           progress: DepthEasing.progress(elapsed: time - last, duration: duration))
            last = time
        }
        let stale = blend.drawnCumulative(at: 150, progress: DepthEasing.progress(elapsed: duration - last, duration: duration))
        #expect(stale < 10 * 0.05)
    }

    /// Levels that finished shrinking are dropped, so a stream of ever new prices doesn't pile them up.
    @Test func finishedLevelsAreDropped() {
        var blend = DepthBlend(isBid: true)
        for i in 0..<2_000 {
            blend.retarget(to: DepthSide(isBid: true, levels: (0..<20).map { DepthSample.level(Double(i * 20 - $0) + 0.5, 1) }), progress: 0.6)
        }
        #expect(blend.prices.count < 20 * 20)
        // Settled on the last book (20 levels), then sent to another one: nothing older is left.
        blend.retarget(to: DepthSide(isBid: true, levels: [DepthSample.level(1, 1)]), progress: 1)
        #expect(blend.prices.count == 21)
    }

    @Test func groupsLevelsCloserThanABucket() {
        let side = DepthSide(isBid: false, levels: (0..<1_000).map { DepthSample.level(100 + Double($0) * 0.01, 1) })
        var levels: [SIMD4<Float>] = []
        DepthBlend(settledOn: side).gpuLevels(base: 100, bucket: 0.5, into: &levels)
        #expect(levels.count <= 21)
        #expect(levels.last?.z == 1_000)
        for level in levels { #expect(abs(Double(level.z) - side.cumulative(at: 100 + Double(level.x))) <= 51) }
        DepthBlend(settledOn: side).gpuLevels(base: 100, bucket: 0, into: &levels)
        #expect(levels.count == 1_000)
    }
}

@Suite struct DepthSceneTests {
    static let size = SIMD2<Float>(1_200, 600)

    static func inputs(_ book: OrderBookSnapshot?, id: Int = 1, range: Double? = nil) -> DepthInputs {
        var inputs = DepthInputs()
        inputs.book = book
        inputs.bookID = id
        inputs.visibleRange = range
        return inputs
    }

    static func advance(_ scene: inout DepthScene, _ time: Double?, _ inputs: DepthInputs) {
        scene.advance(to: time, inputs: inputs, size: size, scale: 2, margin: 40, glowRadius: 18)
    }

    /// 30, 60 and 120 frames a second must show the same picture at the same moment.
    @Test func isFrameRateIndependent() throws {
        func run(fps: Int) throws -> DepthFrame {
            var scene = DepthScene()
            Self.advance(&scene, 0, Self.inputs(DepthSample.realistic()))
            for i in 1...fps { Self.advance(&scene, Double(i) / Double(fps), Self.inputs(DepthSample.realistic())) }
            // The second book arrives at 1 s; look 1/10 s later.
            let second = Self.inputs(DepthSample.realistic(mid: 47_016.5, salt: 3), id: 2)
            Self.advance(&scene, 1, second)
            for i in 1...(fps / 10) { Self.advance(&scene, 1 + Double(i) / Double(fps), second) }
            return try #require(scene.frame)
        }
        let a = try run(fps: 30), b = try run(fps: 60), c = try run(fps: 120)
        #expect(a.progress > 0.5 && a.progress < 1)
        for other in [b, c] {
            #expect(abs(a.progress - other.progress) < 1e-9)
            #expect(abs(a.priceMin - other.priceMin) < (a.priceMax - a.priceMin) * 1e-4)
            #expect(abs(a.sizeMax - other.sizeMax) < a.sizeMax * 1e-3)
        }
    }

    @Test func settlesOnTheBookAndRests() throws {
        var scene = DepthScene()
        let snapshot = DepthSample.realistic()
        Self.advance(&scene, 0, Self.inputs(snapshot))
        #expect(!scene.isAtRest && scene.progress == 0)
        for i in 1...240 { Self.advance(&scene, Double(i) / 120, Self.inputs(snapshot)) }
        #expect(scene.isAtRest && scene.progress == 1 && scene.snap == 1)
        let frame = try #require(scene.frame), book = DepthBook(snapshot)
        #expect(abs(frame.center - 47_012.5) < 1e-6)
        for price in book.bids.prices { #expect(frame.bids.drawnCumulative(at: price, progress: 1) == book.bids.cumulative(at: price)) }
        // A new book wakes it.
        Self.advance(&scene, 3, Self.inputs(DepthSample.realistic(salt: 1), id: 2))
        #expect(!scene.isAtRest)
    }

    /// While the axis is still growing toward a much larger book, the curve stays under the readouts.
    @Test func theCurveNeverLeavesThePlot() throws {
        var scene = DepthScene()
        Self.advance(&scene, 0, Self.inputs(DepthSample.book(bids: [(99, 1), (98, 1)], asks: [(101, 1), (102, 1)])))
        for i in 1...60 { Self.advance(&scene, Double(i) / 60, Self.inputs(DepthSample.book(bids: [(99, 1), (98, 1)], asks: [(101, 1), (102, 1)]))) }
        let big = Self.inputs(DepthSample.book(bids: [(99, 50), (98, 900)], asks: [(101, 70), (102, 10)]), id: 2)
        for i in 60...90 {
            Self.advance(&scene, Double(i) / 60, big)
            let frame = try #require(scene.frame)
            let top = frame.bids.drawnCumulative(at: frame.priceMin, progress: frame.progress)
            #expect(frame.yFraction(top) <= 1 - Double(DepthScene.topInset * 2 / Self.size.y) + 1e-6)
        }
    }

    @Test func anotherMarketStartsFresh() throws {
        var scene = DepthScene()
        Self.advance(&scene, 0, Self.inputs(DepthSample.realistic()))
        Self.advance(&scene, 1, Self.inputs(DepthSample.realistic()))
        Self.advance(&scene, 1.01, Self.inputs(DepthSample.realistic(mid: 2_400.05, tick: 0.1), id: 2))
        let frame = try #require(scene.frame)
        #expect(abs(frame.center - 2_400.05) < 1e-6)
        #expect(frame.bids.prices.allSatisfy { $0 < 2_401 })
        #expect(frame.bids.drawnTotal(progress: frame.progress) == 0)
    }

    @Test func anEmptyBookFadesOutAndKeepsTheView() throws {
        var scene = DepthScene()
        Self.advance(&scene, 0, Self.inputs(DepthSample.realistic()))
        Self.advance(&scene, 1, Self.inputs(DepthSample.realistic()))
        let before = try #require(scene.frame)
        Self.advance(&scene, 1.01, Self.inputs(nil, id: 2))
        Self.advance(&scene, 1.03, Self.inputs(nil, id: 2))
        let during = try #require(scene.frame)
        #expect(during.priceMin == before.priceMin)
        #expect(during.bids.drawnTotal(progress: during.progress) < before.bids.drawnTotal(progress: 1))
        Self.advance(&scene, 2, Self.inputs(nil, id: 2))
        #expect(try #require(scene.frame).bids.drawnTotal(progress: scene.progress) == 0)
    }

    @Test func zoomFollowsTheHandAndResetEases() throws {
        var scene = DepthScene()
        let snapshot = DepthSample.realistic()
        Self.advance(&scene, 0, Self.inputs(snapshot))
        Self.advance(&scene, 1, Self.inputs(snapshot))
        let fitted = try #require(scene.camera).distance
        Self.advance(&scene, 1.01, Self.inputs(snapshot, range: 0.0001))
        #expect(abs(try #require(scene.camera).distance - 4.70125) < 1e-9)
        Self.advance(&scene, 1.02, Self.inputs(snapshot))
        let easing = try #require(scene.camera).distance
        #expect(easing > 4.70125 && easing < fitted)
        // Nonsense falls back to the fitted range, and nothing zooms out past 100%.
        for bad in [Double.nan, .infinity, 0, -1] {
            var fresh = DepthScene()
            Self.advance(&fresh, nil, Self.inputs(snapshot, range: bad))
            #expect(fresh.camera?.distance == fitted)
        }
        var out = DepthScene()
        Self.advance(&out, nil, Self.inputs(snapshot, range: 50))
        #expect(out.camera?.distance == 47_012.5)
        #expect(DepthZoom.range(0.01, zoomedBy: 2) == 0.005 && DepthZoom.range(0.01, zoomedBy: .nan) == 0.01 && DepthZoom.range(0.9, zoomedBy: 0.1) == 1)
    }

    @Test func thousandsOfLevelsAreGroupedToTheScreen() {
        var scene = DepthScene()
        Self.advance(&scene, nil, Self.inputs(DepthSample.realistic(tick: 0.1, levels: 5_000)))
        #expect(scene.bids.levels.count <= Int(Self.size.x) && scene.bids.levels.count > 200)
        #expect(scene.bids.glow.count < scene.bids.levels.count / 2 && scene.bids.glow.count > 20)
        // Grouping loses no size.
        #expect(scene.bids.glow.last?.z == scene.bids.levels.last?.z)
        var small = DepthScene()
        Self.advance(&small, nil, Self.inputs(DepthSample.realistic(levels: 100)))
        #expect(small.bids.levels.count == 100 && small.bids.glow.count <= 200)
    }
}

@Suite struct DepthGlowPointsTests {
    private func points(_ levels: [(Double, Double)], bucket: Double, step: Double) -> [SIMD2<Float>] {
        var result: [SIMD4<Float>] = []
        DepthBlend(settledOn: DepthBook(DepthSample.book(bids: [], asks: levels)).asks).glowPoints(base: 100, bucket: bucket, step: step, into: &result)
        return result.map { SIMD2($0.x, $0.z) }
    }

    @Test func highStepsAndLongTreadsKeepTheirCorners() {
        // The first riser; two low steps close together; a high one; a long tread; low steps to the end, one across a multiple of 5.
        let asks = [(101.0, 1.0), (102, 1), (103, 1), (104, 50), (120, 1), (124, 1), (126, 1)]
        #expect(points(asks, bucket: 5, step: 4) == [[1, 0], [1, 1], [3, 3], [4, 3], [4, 53], [20, 53], [20, 54], [25, 55], [26, 56]])
        // Every corner, when nothing is small.
        #expect(points(asks, bucket: 0.5, step: 0.5).count == 14)
        // One more level on the slope moves none of its points.
        #expect(points(asks + [(125.5, 0)], bucket: 5, step: 4) == points(asks, bucket: 5, step: 4))
        #expect(points([], bucket: 5, step: 4).isEmpty)
        #expect(points([(101, 1)], bucket: 5, step: 4) == [[1, 0], [1, 1]])
    }
}

@Suite struct DepthReadingTests {
    @Test func readsBothSidesAtTheSameDistance() throws {
        var scene = DepthScene()
        let snapshot = DepthSample.book(bids: [(99, 1), (98, 2), (96, 4)], asks: [(101, 3), (102, 5), (104, 7)])
        DepthSceneTests.advance(&scene, nil, DepthSceneTests.inputs(snapshot, range: 0.05))
        let frame = try #require(scene.frame)
        // The view spans 95...105; three quarters across is 102.5.
        let reading = try #require(DepthReading(x: 0.75, frame: frame))
        #expect(!reading.isOnBid)
        #expect(abs(reading.ask.price - 102.5) < 1e-9 && reading.ask.size == 8)
        #expect(abs(reading.bid.price - 97.5) < 1e-9 && reading.bid.size == 3)
        let up = try #require(reading.ask.fraction), down = try #require(reading.bid.fraction)
        #expect(abs(up - 0.025) < 1e-12 && abs(down + 0.025) < 1e-12)
        #expect(abs(reading.bid.x - 0.25) < 1e-9)
        #expect(DepthReading(x: 0.25, frame: frame)?.isOnBid == true)
        #expect(DepthReading(x: 1.2, frame: frame) == nil && DepthReading(x: .nan, frame: frame) == nil)
    }
}
