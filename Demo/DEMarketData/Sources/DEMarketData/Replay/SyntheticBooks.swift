import Foundation

/// Deterministic order books that follow a candle series, for replays without a recorded book.
///
/// Every price keeps its own slowly changing depth, thinner near the middle, with more at round numbers. On top sit
/// walls, planned with a look at the candles ahead: some hold where the price turns, some are eaten as it trades
/// through them, and some are pulled shortly before it arrives.
public struct SyntheticBooks: Sequence, Sendable {
    public var candles: [Candle]
    public var booksPerCandle: Int
    /// Levels on each side.
    public var levels: Int
    /// Steps of the replay's intra-candle walk, so the book's middle matches the forming candle.
    public var ticksPerCandle: Int
    public var seed: UInt64

    public init(candles: [Candle], booksPerCandle: Int = 10, levels: Int = 100, ticksPerCandle: Int = 40, seed: UInt64 = 1) {
        self.candles = candles
        self.booksPerCandle = Swift.max(booksPerCandle, 1)
        self.levels = Swift.max(levels, 1)
        self.ticksPerCandle = Swift.max(ticksPerCandle, 1)
        self.seed = seed
    }

    /// The price step of the books: 1, 2 or 5 times a power of ten, near a fiftieth of a percent of the price.
    public var step: Double {
        guard let price = candles.first?.open, price > 0, price.isFinite else { return 1 }
        let raw = price * 0.0002, base = pow(10, floor(log10(raw)))
        return base * (raw / base < 1.5 ? 1 : raw / base < 3.5 ? 2 : raw / base < 7.5 ? 5 : 10)
    }

    enum Ending: CaseIterable { case holds, eaten, pulled }

    struct Wall {
        var level: Int
        /// Candles between which it rests.
        var from: Int
        var until: Int
        var size: Double
        var ending: Ending
    }

    /// Walls by the candle they appear in.
    func plannedWalls() -> [Wall] {
        var rng = SplitMix64(seed: seed &* 0x5851_F42D_4C95_7F2D)
        var walls: [Wall] = []
        let step = step, reach = 12
        for i in candles.indices {
            let near = candles[Swift.max(0, i - reach)..<Swift.min(candles.count, i + reach + 1)]
            let candle = candles[i]
            let isHigh = candle.high == near.map(\.high).max(), isLow = candle.low == near.map(\.low).min()
            if isHigh || isLow {
                // A turning point: a wall just beyond it that the price tests and leaves.
                let price = isHigh ? candle.high + step * 1.5 : candle.low - step * 1.5
                walls.append(Wall(level: Int((price / step).rounded()), from: i - Int.random(in: 10...45, using: &rng),
                                  until: i + Int.random(in: 6...40, using: &rng), size: Double.random(in: 160...420, using: &rng), ending: .holds))
            } else if Double.random(in: 0...1, using: &rng) < 0.05 {
                // A price the market trades at in this candle: eaten there, or pulled shortly before.
                walls.append(Wall(level: Int((candle.close / step).rounded()), from: i - Int.random(in: 8...35, using: &rng),
                                  until: i + 2, size: Double.random(in: 140...380, using: &rng), ending: Bool.random(using: &rng) ? .eaten : .pulled))
            }
        }
        return walls.sorted { $0.from < $1.from }
    }

    public func makeIterator() -> Iterator { Iterator(self) }

    public struct Iterator: IteratorProtocol, Sendable {
        private let source: SyntheticBooks
        private let step: Double
        private var planned: ArraySlice<Wall>
        /// Resting walls with the part that's left of each.
        private var active: [(wall: Wall, left: Double)] = []
        private var candle = 0
        private var book = 0
        private var path: [Double] = []

        init(_ source: SyntheticBooks) {
            self.source = source
            step = source.step
            planned = source.plannedWalls()[...]
        }

        public mutating func next() -> BookUpdate? { next(withLevels: true) }

        /// Without levels the walls move on just the same, for a book that is only passed by.
        mutating func next(withLevels: Bool) -> BookUpdate? {
            guard candle < source.candles.count else { return nil }
            let current = source.candles[candle]
            let n = source.booksPerCandle, ticks = source.ticksPerCandle
            if book == 0 {
                path = ReplaySource.intraCandlePath(current, steps: ticks, seed: UInt64(truncatingIfNeeded: candle))
                while let wall = planned.first, wall.from <= candle {
                    active.append((wall, 1))
                    planned.removeFirst()
                }
                active.removeAll { $0.wall.until < candle || $0.left < 0.04 }
            }
            let mid = path[book * ticks / n]
            let length = current.closeTime.timeIntervalSince(current.openTime) + 0.001
            let time = current.openTime.addingTimeInterval(length * Double(book) / Double(n))
            let bestBid = Int((mid / step - 0.5).rounded()), bestAsk = bestBid + 1

            var walls: [Int: Double] = [:]
            for i in active.indices {
                let wall = active[i].wall
                let distance = abs(Double(wall.level) - mid / step)
                if distance < 1.2 { active[i].left *= wall.ending == .holds ? 0.93 : 0.6 }
                if wall.ending == .pulled, distance < 9 { active[i].left = 0 }
                // Builds up in a few visible steps rather than all at once.
                let age = Double(candle - wall.from) + Double(book) / Double(n)
                walls[wall.level, default: 0] += wall.size * active[i].left * Swift.min((age / 1.5).rounded(.up) * 0.25, 1)
            }
            let now = candle * n + book
            func level(_ k: Int, depth: Int) -> BookLevel {
                let size = Self.depth(k, at: now, seed: source.seed) * (0.45 + Swift.min(Double(depth) / 25, 1)) * (k % 10 == 0 ? 1.7 : 1) + (walls[k] ?? 0)
                let rounded = (size * 1000).rounded() / 1000
                return BookLevel(price: Double(k) * step, size: rounded, orders: Swift.max(1, Int(size / 1.7)))
            }
            let levels = withLevels ? source.levels : 0
            let update = BookUpdate(time: time, bids: (0..<levels).map { level(bestBid - $0, depth: $0) },
                                    asks: (0..<levels).map { level(bestAsk + $0, depth: $0) })
            book += 1
            if book == n { book = 0; candle += 1 }
            return update
        }

        /// Ordinary size at a price: constant for a while, then another value, at moments that differ per price.
        private static func depth(_ k: Int, at now: Int, seed: UInt64) -> Double {
            var fixed = SplitMix64(seed: seed ^ UInt64(bitPattern: Int64(k)) &* 0x9E37_79B9_7F4A_7C15)
            let r = fixed.next()
            let period = 25 + Int(r % 140), phase = Int((r >> 16) % 1000)
            var changing = SplitMix64(seed: r ^ UInt64(bitPattern: Int64((now + phase) / period)))
            let u = Double(changing.next() >> 11) / Double(1 << 53)
            return 14 * exp(1.4 * (u - 0.5))
        }
    }
}

extension ReplaySource {
    /// The books of the candles delivered as history at once, then each at its moment of the playback.
    /// - Parameter stride: gives only one of this many books of the history, for charts with longer candles.
    func syntheticBook(_ candles: [Candle], history: Int, stride: Int = 1) -> AsyncThrowingStream<BookUpdate, Error> {
        let books = SyntheticBooks(candles: candles, booksPerCandle: booksPerCandle, ticksPerCandle: max(ticksPerCandle, booksPerCandle))
        let speed = speed
        let live = candles.indices.contains(max(history, 1)) ? candles[max(history, 1)].openTime : .distantFuture
        return AsyncThrowingStream { continuation in
            let task = Task {
                let clock = ContinuousClock()
                let start = clock.now
                var iterator = books.makeIterator()
                var index = 0
                while !Task.isCancelled {
                    let isShown = index % stride == 0 || index >= history * books.booksPerCandle
                    index += 1
                    guard let book = iterator.next(withLevels: isShown) else { break }
                    guard isShown else { continue }
                    let ahead = book.time.timeIntervalSince(live)
                    if speed > 0, ahead > 0 {
                        do { try await clock.sleep(until: start + .seconds(ahead / speed)) } catch { break }
                    }
                    continuation.yield(book)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
