import CoreGraphics
import Foundation
import Metal
import Testing
@testable import DEChartEngine

/// Pixels of a snapshot addressed from the top left.
@MainActor struct PixelGrid {
    let width: Int, height: Int
    let bytes: [UInt8]
    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        bytes = try ChartRendererTests.pixels(image)
    }
    /// Compares outside #expect, which would print both images.
    func isIdentical(to other: PixelGrid) -> Bool { bytes == other.bytes }
    func rgb(_ x: Int, _ y: Int) -> SIMD3<Int> {
        let i = (y * width + x) * 4
        return [Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2])]
    }
    /// Summed brightness over the background (13, 15, 20).
    func light(_ x: Int, _ y: Int) -> Int {
        let c = rgb(x, y)
        return max(0, c.x - 13) + max(0, c.y - 15) + max(0, c.z - 20)
    }
    func litColumns(row y: Int, over threshold: Int = 30) -> [Int] { (0..<width).filter { light($0, y) > threshold } }
    func litRows(column x: Int, over threshold: Int = 30) -> [Int] { (0..<height).filter { light(x, $0) > threshold } }
}

@MainActor @Suite struct HeatmapRenderTests {
    /// Flat one-minute candles at 100, drawn over a fixed price axis so positions are easy to compute.
    static func candles(_ count: Int, missing: Range<Int> = 0..<0, first: Int = 0) -> [ChartCandle] {
        (first..<(first + count)).filter { !missing.contains($0) }.map {
            ChartCandle(time: bookStart.addingTimeInterval(Double($0) * 60), open: 100, high: 100.1, low: 99.9, close: 100)
        }
    }

    static func effects(on: Bool = true) -> ChartEffects {
        var e = ChartEffects.standard
        for id in ["grid", "live", "volume", "glow"] { e.setEnabled(false, id) }
        e.setEnabled(on, "heatmap")
        return e
    }

    /// 20 candles over 800 px (40 px each); prices 80...120 over 400 px (10 px per price unit).
    static func renderer(_ candles: [ChartCandle], _ history: OrderBookHistory?, visible: Double = 20, right: Double = 20,
                         prices: ClosedRange<Double> = 80...120, on: Bool = true) throws -> ChartRenderer {
        let r = ChartRenderer()
        try #require(r.isReady, "\(r.setupError ?? "")")
        r.candles = candles
        r.effects = effects(on: on)
        r.viewport = ChartViewport(visibleCount: visible, rightEdge: right, manualPriceRange: prices)
        r.orderBook = history
        return r
    }

    static func draw(_ r: ChartRenderer, width: Int = 800, height: Int = 400) throws -> PixelGrid {
        try PixelGrid(try #require(r.snapshot(width: width, height: height)))
    }

    /// Snapshots with a single bid at `price` in `times`, and a faint book elsewhere so the intensity scale has a floor.
    static func book(_ t: Double, wall: Double?, at price: Double = 90) -> OrderBookSnapshot {
        OrderBookSnapshot(time: bookStart.addingTimeInterval(t), bids: wall.map { [OrderBookLevel(price: price, size: $0)] } ?? [], asks: [])
    }

    @Test func offMeansTheSamePixels() throws {
        #expect(!ChartEffects.standard.isEnabled("heatmap"))
        for preset in ChartPreset.builtIn { #expect(!preset.effects.isEnabled("heatmap")) }
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<200 { history.append(makeBook(at: Double(i) * 6)) }
        let without = try Self.draw(try Self.renderer(Self.candles(20), nil, on: false))
        let off = try Self.draw(try Self.renderer(Self.candles(20), history, on: false))
        let onWithoutData = try Self.draw(try Self.renderer(Self.candles(20), nil))
        let onEmpty = try Self.draw(try Self.renderer(Self.candles(20), OrderBookHistory()))
        let on = try Self.draw(try Self.renderer(Self.candles(20), history))
        #expect(without.isIdentical(to: off) && without.isIdentical(to: onWithoutData) && without.isIdentical(to: onEmpty))
        #expect(!without.isIdentical(to: on))
    }

    /// A wall resting from 3:15 to 5:30 at 90 covers exactly those seconds of the candle slots and that price bucket.
    @Test func aWallLandsAtItsTimeAndPrice() throws {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<40 { history.append(Self.book(Double(i) * 15, wall: (13..<22).contains(i) ? 50 : nil)) }
        let image = try Self.draw(try Self.renderer(Self.candles(20), history))
        let y = 400 - 100 // price 90
        #expect(image.litColumns(row: y) == Array(130..<220)) // 3.25 and 5.5 slots of 40 px
        #expect(image.litRows(column: 157) == Array((y - 5)..<(y + 5))) // 89.5...90.5, beside the candle's body
    }

    /// Irregular snapshot times: each book is held until the next one arrives.
    @Test func irregularSnapshotTimesLandInsideTheirCandle() throws {
        let history = OrderBookHistory(bucketSize: 1, maximumGap: 600)
        for (t, wall) in [(0.0, nil), (61.5, 9.0), (75, nil), (140, nil), (177, 9), (201, nil), (240, nil)] as [(Double, Double?)] {
            history.append(Self.book(t, wall: wall))
        }
        let image = try Self.draw(try Self.renderer(Self.candles(20), history))
        #expect(image.litColumns(row: 300) == Array(41..<50) + Array(118..<134))
    }

    @Test func missingCandlesTakeNoSpace() throws {
        // Minutes 5 to 9 have no candle, but the book kept coming. Candle 10 is then drawn in slot 5.
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<48 { history.append(Self.book(Double(i) * 15, wall: (16..<44).contains(i) ? 50 : nil)) }
        let image = try Self.draw(try Self.renderer(Self.candles(20, missing: 5..<10), history))
        #expect(image.litColumns(row: 300) == Array(160..<240)) // minute 4 in slot 4, minute 10 in slot 5
        // A wall only during the missing minutes is not drawn at all.
        let hidden = OrderBookHistory(bucketSize: 1)
        for i in 0..<48 { hidden.append(Self.book(Double(i) * 15, wall: (22..<30).contains(i) ? 50 : nil)) }
        #expect(try Self.draw(try Self.renderer(Self.candles(20, missing: 5..<10), hidden)).litColumns(row: 300).isEmpty)
    }

    @Test func nothingIsDrawnOutsideTheRecordedTime() throws {
        // Recording runs from 5:00 to 8:00, pauses, and resumes from 12:00 to 13:00.
        let history = OrderBookHistory(bucketSize: 1)
        for i in 20..<32 { history.append(Self.book(Double(i) * 15, wall: 50)) }
        for i in 48..<52 { history.append(Self.book(Double(i) * 15, wall: 50)) }
        let image = try Self.draw(try Self.renderer(Self.candles(20), history))
        #expect(image.litColumns(row: 300) == Array(200..<320) + Array(480..<520))
        // Books from before the first candle or after the last stay outside too.
        let outside = OrderBookHistory(bucketSize: 1)
        for i in -40..<0 { outside.append(Self.book(Double(i) * 15, wall: 50)) }
        #expect(try Self.draw(try Self.renderer(Self.candles(10), outside)).litColumns(row: 300).isEmpty)
        let after = OrderBookHistory(bucketSize: 1)
        for i in 41..<80 { after.append(Self.book(Double(i) * 15, wall: 50)) }
        #expect(try Self.draw(try Self.renderer(Self.candles(10), after)).litColumns(row: 300).isEmpty)
    }

    /// 1,000 candles with 10 snapshots each on 800 px: a pixel covers 12 snapshots. A wall in one snapshot
    /// must stay visible, at the same strength, wherever the camera sits.
    @Test func aShortWallSurvivesZoomingOutAndPanning() throws {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<10_000 { history.append(makeBook(at: Double(i) * 6, levels: 15, walls: i == 5_003 ? [90: 400] : [:])) }
        let candles = Self.candles(1_000)
        let quiet = OrderBookHistory(bucketSize: 1)
        for i in 0..<10_000 { quiet.append(makeBook(at: Double(i) * 6, levels: 15)) }
        let r = try Self.renderer(candles, history, visible: 1_000, right: 1_000)
        let plain = try Self.renderer(candles, quiet, visible: 1_000, right: 1_000)
        var strengths: [Int] = []
        for step in 0..<12 {
            // Quarter-pixel pans, and a slow zoom.
            let viewport = ChartViewport(visibleCount: 1_000 + Double(step) * 7, rightEdge: 1_000 + Double(step) * 0.3125, manualPriceRange: 80...120)
            r.viewport = viewport
            plain.viewport = viewport
            let image = try Self.draw(r), without = try Self.draw(plain)
            let (lo, hi) = viewport.visibleRange(candleCount: 1_000)
            let x = Int((500.3 - lo) / (hi - lo) * 800)
            strengths.append(((x - 3)...(x + 3)).map { image.light($0, 300) - without.light($0, 300) }.max() ?? 0)
        }
        #expect(strengths.min()! > 100, "\(strengths)")
        #expect(strengths.max()! - strengths.min()! <= 2, "\(strengths)")
    }

    /// The newest snapshots aren't merged into the coarse levels yet, and must show up at once all the same.
    @Test func theNewestSnapshotsShowWhenZoomedOut() throws {
        for count in [993, 1_000, 1_007, 1_023] {
            let history = OrderBookHistory(bucketSize: 1)
            for i in 0..<count { history.append(makeBook(at: Double(i) * 6, levels: 15, walls: i == count - 1 ? [90: 400] : [:])) }
            let r = try Self.renderer(Self.candles(103), history, visible: 1_000, right: 1_000) // a pixel covers 12 snapshots
            let image = try Self.draw(r)
            let x = Int(Double(count) / 10 * 0.8)
            func brightest(_ y: Int) -> Int { ((x - 2)...(x + 2)).map { image.light($0, y) }.max()! }
            #expect(brightest(300) > brightest(320) + 100, "\(count) snapshots: \(brightest(300)) over \(brightest(320))")
        }
    }

    /// Zoomed out on the price axis a pixel covers several buckets; a one-bucket wall keeps at least one full row.
    @Test func aThinWallSurvivesACoarsePriceAxis() throws {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<200 { history.append(makeBook(at: Double(i) * 6, mid: 5_000, levels: 900, walls: [4_800: 400])) }
        let r = try Self.renderer(Self.candles(20), history)
        var strengths: [Int] = []
        for step in 0..<10 {
            // 10 to 11 buckets per pixel, moving by fractions of a bucket.
            let low = 3_000 + Double(step) * 1.7
            r.viewport = ChartViewport(visibleCount: 20, rightEdge: 20, manualPriceRange: low...(low + 4_000 + Double(step) * 40))
            let image = try Self.draw(r)
            let y = Int(400 * (1 - (4_800 - low) / (4_000 + Double(step) * 40)))
            strengths.append(((y - 3)...(y + 3)).map { image.light(300, $0) }.max() ?? 0)
        }
        #expect(strengths.min()! > 300 && strengths.max()! - strengths.min()! <= 2, "\(strengths)")
        // 200 to 218 buckets per pixel: only the price pyramid can still find the wall.
        let strength = strengths[0]
        strengths = []
        for step in 0..<10 {
            let span = 80_000 + Double(step) * 800
            r.viewport = ChartViewport(visibleCount: 20, rightEdge: 20, manualPriceRange: 0...span)
            let image = try Self.draw(r)
            let y = Int(400 * (1 - 4_800 / span))
            strengths.append(((y - 3)...(y + 3)).map { image.light(300, $0) }.max() ?? 0)
        }
        #expect(strengths.allSatisfy { abs($0 - strength) <= 2 }, "\(strengths), before \(strength)")
    }

    /// A pause stays empty at every zoom, also where the books around it share a segment, and one draw is enough.
    @Test func pausesStayEmptyWhenZoomedOut() throws {
        // 20 books every 18 seconds, an hour without any, then two a second for 50 minutes.
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<20 { history.append(makeBook(at: Double(i) * 18, levels: 15)) }
        for i in 0..<6_000 { history.append(makeBook(at: 4_000 + Double(i) * 0.5, levels: 15)) }
        for visible in [120.0, 400, 1_600] {
            let image = try Self.draw(Self.renderer(Self.candles(116), history, visible: visible, right: visible))
            let perSecond = 800 / visible / 60
            let lit = image.litColumns(row: 320)
            #expect(lit.filter { Double($0) > 380 * perSecond + 2 && Double($0) < 4_000 * perSecond - 2 } == [], "visible \(visible)")
            #expect(lit.contains { Double($0) < 380 * perSecond + 2 } && lit.last! >= Int(6_950 * perSecond) - 1, "visible \(visible)")
        }
    }

    /// Books shown for half of each second: zoomed out they must form an even band, not a pattern of gaps, in few draws.
    @Test func shortHoldsDrawAnEvenBand() throws {
        let history = OrderBookHistory(bucketSize: 1, maximumGap: 0.5)
        for i in 0..<14_400 { history.append(makeBook(at: Double(i), levels: 15)) }
        for visible in [240.0, 90, 13.3] { // 18, 6.75 and 1 seconds a pixel
            let r = try Self.renderer(Self.candles(240), history, visible: visible, right: 240)
            let image = try Self.draw(r)
            #expect(image.litColumns(row: 320).count >= 799, "visible \(visible)")
            #expect(r.core.heatmapDrawCount <= 30)
        }
        // Zoomed in, the pauses show: 20 pixels a book, half of them lit.
        let slow = OrderBookHistory(bucketSize: 1, maximumGap: 7.5)
        for i in 0..<400 { slow.append(makeBook(at: Double(i) * 15, levels: 15)) }
        let lit = try Self.draw(Self.renderer(Self.candles(100), slow, visible: 10, right: 50)).litColumns(row: 320)
        #expect(lit == (0..<800).filter { $0 % 20 < 10 })
    }

    /// Snapshots that arrive before their candle have no place on the axis yet.
    @Test func snapshotsAheadOfTheNewestCandleWait() throws {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<60 { history.append(makeBook(at: Double(i) * 15, levels: 15)) } // 15 minutes, 10 candles
        #expect(try Self.draw(Self.renderer(Self.candles(10), history)).litColumns(row: 300) == Array(0..<400))
    }

    @Test func appendingLiveMatchesABulkLoad() throws {
        let books = (0..<1_500).map { makeBook(at: Double($0) * 0.8, mid: 100 + Double($0 / 100), walls: [95: 60]) }
        let live = OrderBookHistory(bucketSize: 1)
        let r = try Self.renderer(Self.candles(20), live)
        for (i, book) in books.enumerated() {
            live.append(book)
            if i % 97 == 0 { _ = try Self.draw(r) } // frames in between, so uploads happen in pieces
        }
        let bulk = OrderBookHistory(bucketSize: 1)
        bulk.append(contentsOf: books)
        #expect(try Self.draw(r).isIdentical(to: try Self.draw(try Self.renderer(Self.candles(20), bulk))))
    }

    @Test func staysAlignedWhenCandlesAreAppendedOrTrimmed() throws {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<120 { history.append(Self.book(Double(i) * 15, wall: (44..<48).contains(i) ? 50 : nil)) }
        let buffer = ChartCandleBuffer(candles: Self.candles(12), maxCandles: 20)
        let r = try Self.renderer([], history)
        r.candleBuffer = buffer
        for _ in 0..<4 { _ = try Self.draw(r) }
        #expect(try Self.draw(r).litColumns(row: 300) == Array(440..<480)) // minute 11 in slot 11
        // Appends past the cap drop the five oldest candles, so every slot shifts.
        for c in Self.candles(25)[12...] { buffer.merge(c); r.notifyCandleBufferChanged() }
        for _ in 0..<4 { #expect(try Self.draw(r).litColumns(row: 300) == Array(240..<280)) }
    }

    @Test func bidsAndAsksDiffer() throws {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<200 { history.append(makeBook(at: Double(i) * 6, levels: 15, walls: [90: 8, 110: 8, 93: 4, 107: 4, 88: i == 50 ? 5_000 : 1])) }
        let r = try Self.renderer(Self.candles(20), history)
        r.effects.set(.color([0, 0, 1, 1]), "heatmap", "bidColor")
        r.effects.set(.color([1, 0, 0, 1]), "heatmap", "askColor")
        r.effects.set(.float(0.5), "heatmap", "contrast")
        r.effects.set(.color([0, 1, 0, 1]), "heatmap", "wallColor")
        let image = try Self.draw(r)
        let bid = image.rgb(300, 270), ask = image.rgb(300, 130) // common sizes at 93 and 107
        #expect(bid.z > bid.x + 10 && ask.x > ask.z + 10, "\(bid) \(ask)")
        // The exceptional size at 88, held for the fifth part of candle 5 that snapshot 50 covers, takes the wall color.
        let wall = image.rgb(201, 320)
        #expect(wall.y > 180 && wall.z < 60, "\(wall)")
    }

    /// One order 100,000 times the usual size must not black out the rest of the book.
    @Test func oneHugeOrderDoesNotHideTheOthers() throws {
        func light(huge: Double) throws -> Int {
            let history = OrderBookHistory(bucketSize: 1)
            for i in 0..<200 { history.append(makeBook(at: Double(i) * 6, levels: 15, walls: [90: 20, 91: 5, 105: i == 100 ? huge : 1])) }
            return try Self.draw(try Self.renderer(Self.candles(20), history)).light(300, 300)
        }
        let plain = try light(huge: 1), skewed = try light(huge: 100_000)
        #expect(plain > 200)
        #expect(Double(skewed) > Double(plain) * 0.9, "\(plain) \(skewed)")
    }

    @Test func opacityZeroAndHugeZoomsAreSafe() throws {
        let history = OrderBookHistory(bucketSize: 0.5)
        for i in 0..<500 { history.append(makeBook(at: Double(i) * 6)) }
        let r = try Self.renderer(Self.candles(50), history)
        let base = try Self.draw(try Self.renderer(Self.candles(50), nil))
        r.effects.set(.float(0), "heatmap", "opacity")
        #expect(try Self.draw(r).isIdentical(to: base))
        r.effects = Self.effects()
        for (visible, right, range) in [(10.0, 0.0, 99.999...100.001), (3_000, 3_000, -1e9...1e9), (10, 1e7, 80...120), (3_000, -500, 0...1)] {
            r.viewport = ChartViewport(visibleCount: visible, rightEdge: right, manualPriceRange: range)
            _ = try Self.draw(r)
        }
        // Candles that are unsorted, repeated, or have unusable times.
        var bad = Self.candles(30)
        bad[3].time = bad[20].time
        bad[7].time = Date(timeIntervalSince1970: .nan)
        bad[8].time = Date(timeIntervalSince1970: .infinity)
        bad[9].time = bad[8].time
        r.candles = bad
        _ = try Self.draw(r)
        r.candles = Self.candles(1)
        r.viewport = ChartViewport(visibleCount: 10, rightEdge: 10, manualPriceRange: 80...120)
        #expect(!(try Self.draw(r)).litColumns(row: 300).isEmpty)
        r.candles = []
        r.lineValues = [1, 2, 3]
        r.series = .line
        _ = try Self.draw(r)
    }

    /// Old columns are evicted while earlier frames may still draw them, and two charts share one history.
    @Test func twoChartsShareAHistoryWhileItEvicts() throws {
        let history = OrderBookHistory(bucketSize: 1, memoryBudget: 256 << 10)
        let a = try Self.renderer(Self.candles(2_000), history), b = try Self.renderer(Self.candles(2_000), history)
        for i in 0..<12_000 {
            history.append(makeBook(at: Double(i) * 6, levels: 15))
            if i % 400 == 0 {
                let viewport = ChartViewport(visibleCount: 100, rightEdge: Double(i / 10 + 1), manualPriceRange: 80...120)
                a.viewport = viewport
                b.viewport = viewport
                #expect(try Self.draw(a).isIdentical(to: try Self.draw(b)))
            }
        }
        #expect(history.byteCount <= 256 << 10)
        // Turning the effect off releases what the renderer held.
        a.effects = Self.effects(on: false)
        for _ in 0..<5 { _ = try Self.draw(a) }
        #expect(a.core.heatmapIsIdle)
    }

    /// The iOS Simulator compiles the shaders as MSL 3.2 with its own macros; the heatmap must build there too.
    @Test func heatmapShadersCompileForTheSimulatorFallback() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/DEChartEngine/Shaders/Chart.metal")
        let options = MTLCompileOptions()
        options.languageVersion = .version3_2
        options.preprocessorMacros = ["DECHART_ALLOW_MSL3": NSNumber(value: 1), "DECHART_SIMULATOR": NSNumber(value: 1)]
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: options)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "heatmap_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "heatmap_fragment")
        descriptor.colorAttachments[0].pixelFormat = ChartRenderCore.pixelFormat
        _ = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// The Swift and Metal structs are laid out by hand, so their sizes are pinned.
    @Test func uniformLayoutsMatchTheShader() {
        #expect(MemoryLayout<HeatmapUniforms>.stride == 80)
        #expect(MemoryLayout<HeatmapDrawUniforms>.stride == 48 && MemoryLayout<HeatmapDrawUniforms>.offset(of: \.endMs) == 16)
        #expect(MemoryLayout<OrderBookColumn>.stride == 20)
    }
}
