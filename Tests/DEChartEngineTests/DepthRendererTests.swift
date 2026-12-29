import CoreGraphics
import Foundation
import Metal
import QuartzCore
import Testing
import os
@testable import DEChartEngine

/// Checks what is drawn where, on offscreen frames.
@MainActor @Suite struct DepthRendererTests {
    struct Pixels {
        let width: Int, height: Int, data: [UInt8]
        @MainActor init(_ image: CGImage) throws {
            width = image.width; height = image.height
            data = try ChartRendererTests.pixels(image)
        }
        /// Row 0 is the top.
        subscript(x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
            let i = (y * width + x) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
        func rows(at x: Int, where match: ((r: Int, g: Int, b: Int)) -> Bool) -> [Int] { (0..<height).filter { match(self[x, $0]) } }
    }

    static let green: ((r: Int, g: Int, b: Int)) -> Bool = { $0.g > 240 && $0.r < 10 && $0.b < 10 }
    static let red: ((r: Int, g: Int, b: Int)) -> Bool = { $0.r > 240 && $0.g < 10 && $0.b < 10 }
    static let black: ((r: Int, g: Int, b: Int)) -> Bool = { $0.r == 0 && $0.g == 0 && $0.b == 0 }

    /// Pure colors, no glow, no grid, no labels: 1 px at scale 1, bids and asks on black.
    func plain(_ book: OrderBookSnapshot?, fill: Bool = false, range: Double? = nil) throws -> DepthChartRenderer {
        let renderer = DepthChartRenderer()
        try #require(renderer.isReady, "\(renderer.setupError ?? "?")")
        renderer.style.background = [0, 0, 0, 1]
        renderer.style.bid = [0, 1, 0, 1]
        renderer.style.ask = [1, 0, 0, 1]
        renderer.style.showsLabels = false
        renderer.effects.setEnabled(false, "glow")
        renderer.effects.setEnabled(false, "grid")
        renderer.effects.set(.toggle(fill), "line", "fill")
        renderer.effects.set(.float(2), "line", "width")
        renderer.visibleRange = range
        renderer.book = book
        return renderer
    }

    /// 90...110 over 400 px: 20 px per 1.0 of price. 460 rows with 8% headroom.
    static let simple = DepthSample.book(bids: [(99, 10), (96, 30)], asks: [(101, 20), (105, 60)])

    private func y(_ size: Double, of top: Double, height: Double) -> Double { height - size / top * height * 0.92 }

    @Test func drawsStepsWhereTheBookHasThem() throws {
        let image = try Pixels(try #require(try plain(Self.simple, range: 0.1).snapshot(width: 400, height: 500, scale: 1)))
        // Cumulative bids: 10 from 99 down to 96, then 40. Asks: 20 from 101 up to 105, then 80 (the top).
        for (x, size, color) in [(170, 10.0, Self.green), (130, 10, Self.green), (100, 40, Self.green), (5, 40, Self.green),
                                 (230, 20, Self.red), (290, 20, Self.red), (310, 80, Self.red), (395, 80, Self.red)] {
            let rows = image.rows(at: x, where: color)
            #expect(rows.count == 2, "x \(x): \(rows)")
            let expected = y(size, of: 80, height: 500)
            #expect(rows.allSatisfy { abs(Double($0) + 0.5 - expected) <= 1.5 }, "x \(x): \(rows), expected \(expected)")
        }
        // The spread between 99 and 101 is empty.
        for x in 184...216 { #expect(image.rows(at: x) { !Self.black($0) }.isEmpty, "x \(x)") }
        // Risers: a full-height run at 96 and 105, two columns wide.
        for (price, low, high, color) in [(96.0, 10.0, 40.0, Self.green), (105, 20, 80, Self.red)] {
            let x = Int((price - 90) * 20), middle = Int(y((low + high) / 2, of: 80, height: 500))
            #expect(color(image[x, middle]) && color(image[x - 1, middle]))
            #expect(Self.black(image[x + 2, middle]) && Self.black(image[x - 3, middle]))
        }
    }

    /// Straight edges on whole pixels at any scale: no half-lit rows next to a tread.
    @Test(arguments: [1.0, 2, 3]) func linesAreCrisp(scale: Double) throws {
        let image = try Pixels(try #require(try plain(Self.simple, range: 0.1).snapshot(width: 411 * Int(scale), height: 503 * Int(scale), scale: Float(scale))))
        for x in [130, 300 * Int(scale) + 40] where x < image.width {
            let lit = image.rows(at: x) { !Self.black($0) }
            #expect(lit.count == 2 * Int(scale), "\(lit.count) rows lit at x \(x)")
            for row in lit { #expect(max(image[x, row].r, image[x, row].g) > 250) }
        }
    }

    @Test func fillsUnderTheCurveOnly() throws {
        let image = try Pixels(try #require(try plain(Self.simple, fill: true, range: 0.1).snapshot(width: 400, height: 500, scale: 1)))
        let tread = Int(y(40, of: 80, height: 500))
        #expect(image[50, tread + 20].g > 30 && image[50, tread + 20].r == 0)
        #expect(Self.black(image[50, tread - 20]))
        // Fades downward, and never doubles up where two steps meet.
        #expect(image[50, tread + 20].g > image[50, 495].g && image[50, 495].g > 0)
        #expect(abs(image[79, 495].g - image[82, 495].g) <= 1)
        #expect(Self.black(image[200, 495]))
    }

    @Test func eachSideKeepsItsPlace() throws {
        let bidsOnly = try Pixels(try #require(try plain(DepthSample.book(bids: [(99, 1), (98, 4)], asks: [])).snapshot(width: 300, height: 200, scale: 1)))
        #expect(ChartRendererTests.count(bidsOnly.data) { r, _, _ in r > 10 } == 0)
        #expect(ChartRendererTests.count(bidsOnly.data) { _, g, _ in g > 240 } > 100)
        let asksOnly = try Pixels(try #require(try plain(DepthSample.book(bids: [], asks: [(101, 1), (103, 4)])).snapshot(width: 300, height: 200, scale: 1)))
        #expect(ChartRendererTests.count(asksOnly.data) { _, g, _ in g > 10 } == 0)
        #expect(ChartRendererTests.count(asksOnly.data) { r, _, _ in r > 240 } > 100)
        // Crossed: the bids reach right of the middle and the asks left of it.
        let crossed = try Pixels(try #require(try plain(DepthSample.book(bids: [(102, 5), (95, 1)], asks: [(98, 2), (105, 1)]), range: 0.1)
            .snapshot(width: 400, height: 300, scale: 1)))
        #expect(!crossed.rows(at: 215, where: Self.green).isEmpty)
        #expect(!crossed.rows(at: 185, where: Self.red).isEmpty)
    }

    @Test func nothingToDrawIsJustBackground() throws {
        let bad = DepthSample.book(bids: [(.nan, 1), (99, 0)], asks: [(101, -1), (.infinity, 2)])
        for book in [nil, DepthSample.book(bids: [], asks: []), bad] {
            let image = try Pixels(try #require(try plain(book, fill: true).snapshot(width: 200, height: 100, scale: 1)))
            #expect(ChartRendererTests.count(image.data) { r, g, b in r + g + b > 0 } == 0)
        }
    }

    @Test func extremeInputStaysInBounds() throws {
        let huge = DepthSample.book(bids: [(1e23, 1e23), (1, 1e-300)], asks: [(1.0000001e23, 1e23)])
        let tiny = DepthSample.book(bids: [(1e-12, 1e-12)], asks: [(1.1e-12, 1e-12)])
        let negative = DepthSample.book(bids: [(-5, 1), (-6, 2)], asks: [(-4, 1), (3, 2)])
        let flat = DepthSample.book(bids: [(100, 1)], asks: [(100, 1)])
        for book in [huge, tiny, negative, flat] {
            for range in [nil, 1e-9, 1e9] {
                let image = try Pixels(try #require(try plain(book, range: range).snapshot(width: 200, height: 100, scale: 2)))
                #expect(image.rows(at: 100) { _ in true }.count == 100)
                // A garbage triangle would flood the picture.
                #expect(ChartRendererTests.count(image.data) { r, g, b in r + g + b > 0 } < 200 * 100 / 3)
            }
        }
        #expect(try plain(Self.simple).snapshot(width: 0, height: 100) == nil)
        #expect(try plain(Self.simple).snapshot(width: 100, height: 1 << 20) == nil)
    }

    /// Halfway through a move, a tread sits between its old and new height, and it lands exactly.
    @Test func easesBetweenBooks() throws {
        let renderer = try plain(DepthSample.book(bids: [(99, 20)], asks: [(101, 80)]), range: 0.1)
        for t in [0.0, 1, 2] { _ = renderer.snapshot(width: 400, height: 500, scale: 1, time: t, animated: true) }
        renderer.book = DepthSample.book(bids: [(99, 60)], asks: [(101, 80)])
        func row(_ time: Double) throws -> Double {
            let image = try Pixels(try #require(renderer.snapshot(width: 400, height: 500, scale: 1, time: time, animated: true)))
            let rows = image.rows(at: 100) { $0.g > 120 }
            return Double(rows.reduce(0, +)) / Double(max(rows.count, 1)) + 0.5
        }
        #expect(abs(try row(2.1) - y(20, of: 80, height: 500)) <= 1)
        let half = DepthEasing.progress(elapsed: 0.05, duration: Double(renderer.effects.float("live", "smoothing")))
        #expect(abs(try row(2.15) - y(20 + 40 * half, of: 80, height: 500)) <= 1.5)
        #expect(abs(try row(4) - y(60, of: 80, height: 500)) <= 1)
        // A still of the same renderer shows the finished book, whatever the clock says.
        let still = try Pixels(try #require(renderer.snapshot(width: 400, height: 500, scale: 1)))
        #expect(still.rows(at: 100, where: Self.green).allSatisfy { abs(Double($0) + 0.5 - y(60, of: 80, height: 500)) <= 1.5 })
    }

    /// Levels that are gone, or haven't begun to grow, leave no line along the bottom.
    @Test func movedLevelsLeaveNothingBehind() throws {
        let before = DepthSample.book(bids: [(99, 20), (96, 5)], asks: [(101, 20), (103, 0.01), (106, 60)])
        let after = DepthSample.book(bids: [(97, 0.02), (95, 25)], asks: [(98, 30), (106, 50)])
        func still(_ book: OrderBookSnapshot) throws -> [UInt8] {
            let renderer = try plain(book, range: 0.1)
            return try ChartRendererTests.pixels(try #require(renderer.snapshot(width: 400, height: 500, scale: 1)))
        }
        let renderer = try plain(before, range: 0.1)
        func frame(_ time: Double) throws -> [UInt8] {
            try ChartRendererTests.pixels(try #require(renderer.snapshot(width: 400, height: 500, scale: 1, time: time, animated: true)))
        }
        for t in stride(from: 0.0, through: 3, by: 0.1) { _ = try frame(t) }
        #expect(try frame(3.1) == still(before))
        renderer.book = after
        for t in stride(from: 3.2, through: 7, by: 0.1) { _ = try frame(t) }
        #expect(try frame(7.1) == still(after))
        // The moment another book arrives, the picture is still the old one: nothing pops up at its prices.
        renderer.book = before
        #expect(try frame(7.1) == still(after))
        // But a tiny level at the touch is drawn, however low.
        let tiny = try Pixels(try #require(try plain(after, range: 0.1).snapshot(width: 400, height: 500, scale: 1)))
        #expect(!tiny.rows(at: 120, where: { $0.g > 100 }).isEmpty)
    }

    /// Every frame slot must be brought up to date, whichever one draws next.
    @Test func reusedSlotsMatchAFreshRenderer() throws {
        let old = try plain(DepthSample.realistic(levels: 100), fill: true)
        for _ in 0..<5 { _ = old.snapshot(width: 500, height: 300) }
        old.book = DepthSample.realistic(levels: 60, salt: 9)
        let fresh = try plain(DepthSample.realistic(levels: 60, salt: 9), fill: true)
        let expected = try ChartRendererTests.pixels(try #require(fresh.snapshot(width: 500, height: 300)))
        for _ in 0..<4 { #expect(try ChartRendererTests.pixels(try #require(old.snapshot(width: 500, height: 300))) == expected) }
        // And after the buffers had to grow.
        old.book = DepthSample.realistic(tick: 0.1, levels: 5_000)
        let large = try plain(DepthSample.realistic(tick: 0.1, levels: 5_000), fill: true)
        let all = try ChartRendererTests.pixels(try #require(large.snapshot(width: 500, height: 300)))
        for _ in 0..<4 { #expect(try ChartRendererTests.pixels(try #require(old.snapshot(width: 500, height: 300))) == all) }
    }

    /// The price and size lines follow the camera in every slot, not only in the one that draws first.
    @Test func gridLinesFollowTheView() throws {
        func withGrid(_ range: Double) throws -> DepthChartRenderer {
            let renderer = try plain(Self.simple, range: range)
            renderer.effects.setEnabled(true, "grid")
            return renderer
        }
        func draw(_ renderer: DepthChartRenderer) throws -> [UInt8] {
            try ChartRendererTests.pixels(try #require(renderer.snapshot(width: 1200, height: 300)))
        }
        func lines(_ renderer: DepthChartRenderer) throws -> [Float] {
            let state = DepthFrameState()
            renderer.frameState = state
            _ = try draw(renderer)
            let frame = try #require(state.frame)
            return DepthRenderCore.gridLines(frame, effects: renderer.effects, size: [1200, 300], scale: 2).map(\.rect.x)
        }
        let renderer = try withGrid(0.03)
        #expect(try lines(renderer) != lines(withGrid(0.021)))
        for _ in 0..<4 { _ = try draw(renderer) }
        renderer.visibleRange = 0.021
        let expected = try draw(withGrid(0.021))
        for _ in 0..<4 { #expect(try draw(renderer) == expected) }
    }

    /// Grouping thousands of levels moves the line by two pixels at most, and leaves the glow around it as it was.
    @Test func groupedLevelsLookLikeAllOfThem() throws {
        func render(exact: Bool, glow: Bool) throws -> Pixels {
            let renderer = try plain(DepthSample.realistic(tick: 0.1, levels: 5_000))
            renderer.effects.setEnabled(glow, "glow")
            if exact { renderer.core.drawEveryLevel() }
            return try Pixels(try #require(renderer.snapshot(width: 800, height: 400)))
        }
        let line = try render(exact: false, glow: false), lineOfAll = try render(exact: true, glow: false)
        func isNearLine(_ image: Pixels, _ x: Int, _ y: Int, within d: Int) -> Bool {
            for v in max(y - d, 0)...min(y + d, image.height - 1) {
                for u in max(x - d, 0)...min(x + d, image.width - 1) where !Self.black(image[u, v]) { return true }
            }
            return false
        }
        var strays = 0, lit = 0
        for y in 0..<line.height { for x in 0..<line.width {
            if !Self.black(line[x, y]) { lit += 1; if !isNearLine(lineOfAll, x, y, within: 2) { strays += 1 } }
            if !Self.black(lineOfAll[x, y]), !isNearLine(line, x, y, within: 2) { strays += 1 }
        } }
        #expect(strays == 0 && lit > 2_000)

        let glow = try render(exact: false, glow: true), glowOfAll = try render(exact: true, glow: true)
        var largest = 0, glowing = 0
        for y in 0..<glow.height { for x in 0..<glow.width where !isNearLine(line, x, y, within: 3) {
            let p = glow[x, y], q = glowOfAll[x, y]
            largest = max(largest, abs(p.r - q.r), abs(p.g - q.g))
            if max(q.r, q.g) > 20 { glowing += 1 }
        } }
        #expect(largest <= 16 && glowing > 5_000, "largest difference \(largest) of 255, \(glowing) glowing pixels")
    }

    @Test func glowLightsTheSurroundings() throws {
        let renderer = try plain(Self.simple, range: 0.1)
        let row = Int(y(10, of: 80, height: 500)) - 8
        let dark = try Pixels(try #require(renderer.snapshot(width: 400, height: 500, scale: 1)))
        #expect(Self.black(dark[150, row]))
        renderer.effects.setEnabled(true, "glow")
        let lit = try Pixels(try #require(renderer.snapshot(width: 400, height: 500, scale: 1)))
        #expect(lit[150, row].g > 20 && lit[150, row].r == 0)
    }

    @Test func gridLinesMatchTheLabels() throws {
        let renderer = try plain(Self.simple, range: 0.1)
        renderer.style.showsLabels = true
        renderer.effects.setEnabled(true, "grid")
        renderer.effects.set(.float(1), "grid", "opacity")
        let state = DepthFrameState()
        renderer.frameState = state
        let image = try Pixels(try #require(renderer.snapshot(width: 800, height: 1_000, scale: 2)))
        let frame = try #require(state.frame)
        let ticks = frame.priceAxis(width: 400, digits: 0).ticks.filter { abs($0.value - 100) > 1 && $0.value > 91 && $0.value < 109 }
        #expect(!ticks.isEmpty)
        for tick in ticks {
            let x = Int((frame.xFraction(tick.value) * 800).rounded())
            #expect((x - 1...x + 1).contains { image[$0, 30].b > 60 }, "no line at \(tick.value)")
        }
        #expect(frame.sizeAxis(height: 500).ticks.allSatisfy { $0.value <= 80 })
    }

    @Test func aChartAtRestIsIdle() async throws {
        let renderer = try plain(Self.simple)
        let state = DepthFrameState()
        renderer.frameState = state
        state.observe {}
        #expect(!renderer.core.isIdle)
        for i in 0..<180 { _ = renderer.snapshot(width: 100, height: 60, time: Double(i) / 60, animated: true) }
        #expect(renderer.core.isIdle)
        try await Task.sleep(for: .milliseconds(20))
        // Further frames change nothing, so the labels aren't redrawn.
        let sent = state.notificationsSent
        for i in 180..<200 { _ = renderer.snapshot(width: 100, height: 60, time: Double(i) / 60, animated: true) }
        try await Task.sleep(for: .milliseconds(20))
        #expect(state.notificationsSent == sent)
        // A pulsing glow keeps drawing.
        renderer.effects = ChartPreset.ember.effects
        #expect(!renderer.core.isIdle)
    }

    /// The on-screen path, on a layer that is in no window: frames are drawn while the book eases, then none until something changes.
    @Test func drawsToALayerOnlyWhileSomethingMoves() throws {
        let renderer = try plain(Self.simple)
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 200, height: 100)
        renderer.core.configure(layer: layer)
        let frames = OSAllocatedUnfairLock(initialState: 0)
        renderer.core.onTiming = { _, _ in frames.withLock { $0 += 1 } }
        func present(_ count: Int, from time: Double) throws -> Int {
            frames.withLock { $0 = 0 }
            for i in 0..<count {
                try autoreleasepool {
                    let drawable = try #require(layer.nextDrawable())
                    let now = time + Double(i) / 20
                    renderer.core.renderToDrawable(drawable, startedAt: now, waitEnded: now)
                }
            }
            return frames.withLock { $0 }
        }
        #expect(try present(40, from: 10) > 4)
        #expect(try present(5, from: 12) == 0)
        // Assigning the same values is not a change; a new book, look or zoom is.
        renderer.book = Self.simple
        let sameStyle = renderer.style
        renderer.style = sameStyle
        renderer.setScale(2)
        #expect(try present(5, from: 13) == 0)
        renderer.book = DepthSample.book(bids: [(99, 12)], asks: [(101, 20)])
        #expect(try present(40, from: 14) > 2)
        #expect(try present(5, from: 17) == 0)
        renderer.style.ask = [0, 0, 1, 1]
        #expect(try present(5, from: 18) >= 1)
        layer.drawableSize = CGSize(width: 220, height: 100)
        #expect(try present(5, from: 19) >= 1)
    }

    @Test func theDisplayLinkDrawsAndStops() async throws {
        let renderer = try plain(Self.simple)
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 200, height: 100)
        let frames = OSAllocatedUnfairLock(initialState: 0)
        renderer.core.onTiming = { _, _ in frames.withLock { $0 += 1 } }
        renderer.startDisplayLink(layer: layer, scale: 2, maximumFPS: 60)
        #expect(layer.device != nil && layer.pixelFormat == ChartRenderCore.pixelFormat)
        try await Task.sleep(for: .milliseconds(400))
        let drawn = frames.withLock { $0 }
        #expect(drawn > 0)
        renderer.stopDisplayLink()
        try await Task.sleep(for: .milliseconds(100))
        renderer.style.ask = [0, 0, 1, 1]
        let stopped = frames.withLock { $0 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(frames.withLock { $0 } == stopped)
    }

    /// The Simulator's shaders are the same source with other options; they must at least compile and hold every function.
    @Test func simulatorShadersCompile() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let url = try #require(Bundle.module.url(forResource: "Chart", withExtension: "metal", subdirectory: "Shaders"))
        let options = MTLCompileOptions()
        options.languageVersion = .version3_2
        options.preprocessorMacros = ["DECHART_ALLOW_MSL3": NSNumber(value: 1), "DECHART_SIMULATOR": NSNumber(value: 1)]
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: options)
        #expect(ShaderLibrary.requiredFunctions.isSubset(of: Set(library.functionNames)))
        #expect(ShaderLibrary.requiredFunctions.isSuperset(of: ["depth_fill_vertex", "depth_line_vertex", "depth_line_fragment", "depth_glow_vertex", "depth_glow_fragment", "depth_light_fragment"]))
    }

    /// The second launch takes the pipelines from the archive, which is separate from the candle chart's.
    @Test func pipelinesAreCachedOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dechart-depth-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(DepthChartRenderer(pipelineCacheDirectory: directory).isReady)
        let first = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(first.filter { $0.hasSuffix(".mtl4archive") }.count == 1)
        let second = DepthChartRenderer(pipelineCacheDirectory: directory)
        second.book = Self.simple
        #expect(second.snapshot(width: 100, height: 60) != nil)
        #expect(ChartRenderer(useInMemoryShaderCache: true, pipelineCacheDirectory: directory).isReady)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".mtl4archive") }.count == 2)
    }
}
