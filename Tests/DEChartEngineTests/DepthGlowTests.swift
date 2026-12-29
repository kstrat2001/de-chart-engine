import CoreGraphics
import Testing
import simd
@testable import DEChartEngine

/// The glow is one halo around the whole curve, not one per step.
@MainActor @Suite struct DepthGlowTests {
    typealias Pixels = DepthRendererTests.Pixels

    /// Pure green bids and red asks on black with the Neon glow at an intensity that never clips.
    private func renderer(_ book: OrderBookSnapshot, range: Double? = nil, glow: Bool = true) throws -> DepthChartRenderer {
        let renderer = try DepthRendererTests().plain(book, range: range)
        renderer.effects.setEnabled(glow, "glow")
        renderer.effects.set(.float(0.9), "glow", "intensity")
        renderer.effects.set(.float(16), "glow", "radius")
        renderer.effects.set(.float(1.2), "glow", "falloff")
        renderer.effects.set(.float(0), "glow", "coreHeat")
        return renderer
    }

    /// Equal steps on both sides around 1,000: `count` levels fill the view.
    private func staircase(_ count: Int, size: Double = 1) -> OrderBookSnapshot {
        DepthSample.book(bids: (0..<count).map { (999.5 - Double($0) * 100 / Double(count), size) },
                         asks: (0..<count).map { (1_000.5 + Double($0) * 100 / Double(count), size) })
    }

    /// Brightness along the line through the middles of the treads, moved `offset` pixels away from the curve (up is positive),
    /// over the middle half of the bid side.
    private func parallel(_ image: Pixels, steps: Int, offset: Double) -> [Double] {
        // The bids climb from the middle to the left edge; the top level is at 92% of the height.
        let width = Double(image.width) / 2, height = Double(image.height) * 0.92
        let slope = SIMD2(-width, height) / (width * width + height * height).squareRoot(), normal = SIMD2(slope.y, -slope.x) * -1
        let start = SIMD2(width, height / Double(steps) / 2)
        func value(_ p: SIMD2<Double>) -> Double {
            let x = p.x - 0.5, y = Double(image.height) - p.y - 0.5
            let i = Int(x.rounded(.down)), j = Int(y.rounded(.down)), u = x - Double(i), v = y - Double(j)
            func g(_ i: Int, _ j: Int) -> Double { Double(image[i, j].g) }
            return (g(i, j) * (1 - u) + g(i + 1, j) * u) * (1 - v) + (g(i, j + 1) * (1 - u) + g(i + 1, j + 1) * u) * v
        }
        let length = (width * width + height * height).squareRoot()
        return stride(from: length * 0.25, through: length * 0.75, by: 1).map { value(start + slope * $0 + (normal.y > 0 ? normal : -normal) * offset) }
    }

    /// How far the brightness falls between two brighter places, as a share of the average.
    private func dip(_ values: [Double]) -> Double {
        var left = values, right = values
        for i in values.indices.dropFirst() { left[i] = max(left[i], left[i - 1]) }
        for i in values.indices.dropLast().reversed() { right[i] = max(right[i], right[i + 1]) }
        let deepest = values.indices.map { min(left[$0], right[$0]) - values[$0] }.max() ?? 0
        return deepest / (values.reduce(0, +) / Double(values.count))
    }

    /// The steps are up to 37 x 32 px, and the glow's radius is 32 px.
    @Test(arguments: [12, 20, 40, 100, 1_000])
    func theHaloOfAStaircaseHasNoSeams(steps: Int) throws {
        let image = try Pixels(try #require(try renderer(staircase(steps), range: 0.1).snapshot(width: 900, height: 420)))
        for offset in [-60.0, -45, -30, 30, 45, 60] {
            let values = parallel(image, steps: steps, offset: offset), dip = dip(values)
            #expect(values.min()! > 12)
            #expect(dip < 0.1, "\(steps) steps, \(offset) px from the curve")
        }
    }

    /// Neither ripples nor second halos: straight up from the curve and straight down from it, the light only fades.
    /// The books have risers far taller than the glow, tiny steps and wide gaps.
    @Test(arguments: [20, 60, 150, 1_000])
    func theLightOnlyFadesAwayFromTheCurve(levels: Int) throws {
        let chart = try renderer(DepthSample.realistic(tick: levels > 150 ? 0.1 : 1, levels: levels))
        for time in stride(from: 0, to: 1, by: 0.05) { _ = chart.snapshot(width: 1_200, height: 560, time: time, animated: true) }
        func check(_ image: CGImage, _ line: CGImage, _ name: String) throws {
            let image = try Pixels(image), line = try Pixels(line)
            var worst = 0, lit = 0
            for x in stride(from: 4, to: image.width - 4, by: 7) where abs(x - image.width / 2) > 40 {
                let isBid = x < image.width / 2
                let covered = line.rows(at: x) { !DepthRendererTests.black($0) }
                guard let top = covered.first, let bottom = covered.last else { continue }
                func light(_ y: Int) -> Int { isBid ? image[x, y].g : image[x, y].r }
                for rows in [Array((0..<max(top - 10, 0)).reversed()), Array(min(bottom + 11, image.height)..<image.height)] {
                    var least = Int.max
                    for y in rows {
                        worst = max(worst, light(y) - least)
                        least = min(least, light(y))
                        if light(y) > 20 { lit += 1 }
                    }
                }
            }
            #expect(worst <= 12 && lit > 2_000, "\(name): \(worst) of 255 brighter further out, \(lit) lit pixels")
        }
        func frame(_ time: Double, glow: Bool) throws -> CGImage {
            chart.effects.setEnabled(glow, "glow")
            return try #require(chart.snapshot(width: 1_200, height: 560, time: time, animated: true))
        }
        try check(frame(1, glow: true), frame(1, glow: false), "at rest")
        chart.book = DepthSample.realistic(mid: 47_015.5, tick: levels > 150 ? 0.1 : 1, levels: levels, salt: 5)
        for time in [1.0, 1.02, 1.05, 1.1, 1.2, 1.4] { try check(frame(time, glow: true), frame(time, glow: false), "at \(time)") }
    }

    @Test func theSidesDoNotMix() throws {
        for (levels, spread) in [(20, 0.5), (400, 0.05)] {
            let book = DepthSample.book(bids: (0..<levels).map { (1_000 - spread - Double($0) * 20 / Double(levels), 1) },
                                        asks: (0..<levels).map { (1_000 + spread + Double($0) * 20 / Double(levels), 1) })
            let image = try Pixels(try #require(try renderer(book).snapshot(width: 900, height: 420)))
            let line = try Pixels(try #require(try renderer(book, glow: false).snapshot(width: 900, height: 420)))
            var mixed = 0, lit = 0
            for y in 0..<image.height { for x in 0..<image.width where DepthRendererTests.black(line[x, y]) {
                let p = image[x, y]
                mixed = max(mixed, min(p.r, p.g)); lit = max(lit, p.g)
            } }
            #expect(mixed == 0 && lit > 200, "both colors up to \(mixed) of 255 in one pixel")
        }
    }

    /// The light does not jump when a new book arrives, though its levels split the drawn steps, and nothing stays behind.
    @Test(arguments: [20, 60, 150])
    func movedLevelsLeaveNoLight(levels: Int) throws {
        let before = DepthSample.realistic(levels: levels), after = DepthSample.realistic(mid: 47_015.5, levels: levels, salt: 5)
        let range = Double(levels) * 2.5e-5
        func still(_ book: OrderBookSnapshot) throws -> [UInt8] {
            try ChartRendererTests.pixels(try #require(try renderer(book, range: range).snapshot(width: 900, height: 420)))
        }
        func difference(_ a: [UInt8], _ b: [UInt8]) -> Int { zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0 }
        let chart = try renderer(before, range: range)
        func frame(_ time: Double) throws -> [UInt8] {
            try ChartRendererTests.pixels(try #require(chart.snapshot(width: 900, height: 420, time: time, animated: true)))
        }
        for t in stride(from: 0.0, through: 3, by: 0.1) { _ = try frame(t) }
        #expect(try frame(3) == still(before))
        chart.book = after
        #expect(try difference(frame(3), still(before)) <= 12)
        #expect(try difference(frame(3.05), still(before)) > 50)
        for t in stride(from: 3.1, through: 7, by: 0.1) { _ = try frame(t) }
        #expect(try difference(frame(7.1), still(after)) <= 12)
    }

    /// Beside a straight line the light falls as it does for the candle chart's line.
    @Test func theFalloffIsTheLinesOwn() {
        let looks = [ChartEffects.depth, ChartPreset.neon.effects, ChartPreset.ember.effects, ChartPreset.synthwave.effects]
        for effects in looks {
            let line = LineUniforms(effects: effects, viewportSize: [900, 400], scale: 2, time: 0)
            let kernels = DepthGlow.kernels(line)
            #expect(kernels.min() >= 0)
            for d in stride(from: line.halfWidth + 2, to: line.extent, by: 1) {
                let goal = exp(-pow((d - line.halfWidth) / line.glowRadius, line.glowFalloff))
                #expect(abs(DepthGlow.light(kernels, at: d / line.extent) - goal) < 0.035)
            }
        }
        #expect(DepthGlow.kernels(LineUniforms(effects: ChartPreset.minimal.effects, viewportSize: [900, 400], scale: 2, time: 0)) == .zero)
    }
}
