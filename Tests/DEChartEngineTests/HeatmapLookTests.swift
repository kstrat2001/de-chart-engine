import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DEChartEngine

/// A synthetic market with an order book whose walls build, get pulled, and get eaten. For looking at and timing.
struct HeatmapScene {
    var candles: [ChartCandle] = []
    var books: [OrderBookSnapshot] = []

    init(candles count: Int, booksPerCandle: Int, levels: Int, bucket: Double, seed: UInt64 = 5) {
        var rng = SeededGenerator(state: seed)
        let steps = max(booksPerCandle, 8)
        var price = 47_000.0
        var path: [Double] = []
        var drift = 0.0
        for _ in 0..<count {
            drift = drift * 0.8 + Double.random(in: -7...7, using: &rng)
            for _ in 0..<steps {
                price += (drift + Double.random(in: -52...52, using: &rng)) / sqrt(Double(steps) / 4)
                path.append(price)
            }
        }
        for i in 0..<count {
            let part = path[(i * steps)..<((i + 1) * steps)]
            let open = i == 0 ? 47_000 : path[i * steps - 1]
            candles.append(ChartCandle(time: bookStart.addingTimeInterval(Double(i) * 60), open: open, high: max(open, part.max()!),
                                       low: min(open, part.min()!), close: part.last!, volume: Double.random(in: 5...60, using: &rng)))
        }
        // Walls: a price, a life in steps, a size. Many sit at the extremes the price is about to turn at.
        struct Wall { var price: Double; var from: Int; var to: Int; var size: Double }
        var walls: [Wall] = []
        for i in stride(from: steps * 6, to: path.count - steps * 6, by: steps) {
            let near = path[(i - steps * 5)...(i + steps * 5)]
            if path[i] == near.max()! || path[i] == near.min()! || Double.random(in: 0...1, using: &rng) < 0.05 {
                let above = Bool.random(using: &rng)
                let turn = path[i] == near.max()! ? path[i] + bucket * 2 : path[i] == near.min()! ? path[i] - bucket * 2
                    : path[i] + (above ? 1 : -1) * Double.random(in: 80...700, using: &rng)
                walls.append(Wall(price: (turn / bucket / 5).rounded() * bucket * 5, from: i - steps * Int.random(in: 8...60, using: &rng),
                                  to: i + steps * Int.random(in: 4...50, using: &rng), size: Double.random(in: 130...600, using: &rng)))
            }
        }
        var texture: [Int: Double] = [:]
        for b in 0..<(count * booksPerCandle) {
            let step = b * steps / booksPerCandle
            let mid = path[step]
            var sizes: [Int: Double] = [:]
            func add(_ k: Int) {
                let distance = abs(Double(k) * bucket - mid) / bucket
                // Each price keeps its own slowly changing depth, which is what makes the streaks.
                let old = texture[k] ?? exp(Double.random(in: -0.7...0.7, using: &rng))
                let next = Double.random(in: 0...1, using: &rng) < 0.04 ? exp(Double.random(in: -0.7...0.7, using: &rng)) : old
                texture[k] = next
                sizes[k] = 14 * next * (0.5 + min(distance / 30, 1)) * (k % 10 == 0 ? 1.7 : 1)
            }
            let center = Int((mid / bucket).rounded())
            for d in 1...levels { add(center - d); add(center + d) }
            for (n, w) in walls.enumerated() where step >= w.from && step < w.to {
                let k = Int((w.price / bucket).rounded())
                if abs(w.price - mid) < bucket { walls[n].size *= 0.35 } // eaten while the price trades there
                let grown = min(Double(step - w.from) / Double(steps * 3), 1)
                if sizes[k] != nil, walls[n].size > 5 { sizes[k]! += walls[n].size * grown }
            }
            let sorted = sizes.sorted { $0.key < $1.key }
            books.append(OrderBookSnapshot(
                time: bookStart.addingTimeInterval(Double(b) * 60 / Double(booksPerCandle)),
                bids: sorted.filter { $0.key < center }.reversed().map { OrderBookLevel(price: Double($0.key) * bucket, size: $0.value) },
                asks: sorted.filter { $0.key > center }.map { OrderBookLevel(price: Double($0.key) * bucket, size: $0.value) }))
        }
    }

    func history(bucket: Double) -> OrderBookHistory {
        let h = OrderBookHistory(bucketSize: bucket)
        h.append(contentsOf: books)
        return h
    }
}

/// Writes PNGs to look at when DECHART_RENDER_DIR is set (TEST_RUNNER_DECHART_RENDER_DIR for xcodebuild).
@MainActor @Suite struct HeatmapLookTests {
    nonisolated static let directory = ProcessInfo.processInfo.environment["DECHART_RENDER_DIR"]

    @Test(.enabled(if: directory != nil)) func renderForReview() throws {
        let r = ChartRenderer()
        r.effects.setEnabled(true, "heatmap")
        func write(_ name: String) throws {
            let image = try #require(r.snapshot(width: 2400, height: 1200))
            let url = URL(fileURLWithPath: Self.directory!).appendingPathComponent("\(name).png")
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            #expect(CGImageDestinationFinalize(destination))
        }
        let near = HeatmapScene(candles: 240, booksPerCandle: 10, levels: 110, bucket: 10)
        r.candles = near.candles
        r.orderBook = near.history(bucket: 10)
        r.viewport = ChartViewport(visibleCount: 130)
        try write("near")
        r.viewport = ChartViewport(visibleCount: 30)
        try write("close")
        let far = HeatmapScene(candles: 1_000, booksPerCandle: 10, levels: 100, bucket: 10)
        r.candles = far.candles
        r.orderBook = far.history(bucket: 10)
        r.viewport = ChartViewport(visibleCount: 1_000)
        try write("far")
        let shallow = HeatmapScene(candles: 240, booksPerCandle: 10, levels: 20, bucket: 10)
        r.candles = shallow.candles
        r.orderBook = shallow.history(bucket: 10)
        r.viewport = ChartViewport(visibleCount: 130)
        try write("twenty")
    }
}
