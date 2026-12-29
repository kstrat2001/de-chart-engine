import Foundation
import Metal
import Testing
@testable import DEChartEngine

let bookStart = Date(timeIntervalSince1970: 1_700_000_040)

/// A book with `levels` a side at `step`, size 1 everywhere, plus overrides by price.
func makeBook(at seconds: Double, mid: Double = 100, step: Double = 1, levels: Int = 20, size: Double = 1,
              walls: [Double: Double] = [:]) -> OrderBookSnapshot {
    func level(_ price: Double) -> OrderBookLevel { OrderBookLevel(price: price, size: walls[price] ?? size) }
    return OrderBookSnapshot(time: bookStart.addingTimeInterval(seconds),
                             bids: (1...max(levels, 1)).map { level(mid - Double($0) * step) },
                             asks: (1...max(levels, 1)).map { level(mid + Double($0) * step) })
}

/// SplitMix64, so failures repeat.
struct BookGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct OrderBookHistoryTests {
    @Test func sizesSurviveTheEncodingAcrossMagnitudes() throws {
        for size in [0.000_01, 0.0123, 1, 47.25, 9_999, 3.2e9] {
            for side in [OrderBookHistory.Side.bid, .ask] {
                let decoded = try #require(OrderBookHistory.decode(OrderBookHistory.encode(size, side: side)))
                #expect(abs(decoded.size / size - 1) < 0.001)
                #expect(decoded.side == side)
            }
        }
        #expect(OrderBookHistory.decode(0) == nil)
        for bad in [0, -1, Double.nan, .infinity] { #expect(OrderBookHistory.encode(bad, side: .bid) == 0) }
        // Larger sizes never encode lower, so a max over codes is a max over sizes.
        #expect(OrderBookHistory.encode(2, side: .bid) > OrderBookHistory.encode(1.9, side: .bid))
    }

    @Test func readsBackWhatRestedAtATimeAndPrice() throws {
        let history = OrderBookHistory(bucketSize: 1)
        history.append(makeBook(at: 0, walls: [95: 40]))
        history.append(makeBook(at: 10, walls: [105: 70]))
        history.append(makeBook(at: 20))
        #expect(history.count == 3)
        let wall = try #require(history.restingSize(at: bookStart.addingTimeInterval(4), price: 95.2))
        #expect(abs(wall.size - 40) < 0.1 && wall.side == .bid && wall.price == 95)
        // The next snapshot replaces the book.
        #expect(abs(try #require(history.restingSize(at: bookStart.addingTimeInterval(10), price: 95)).size - 1) < 0.01)
        let ask = try #require(history.restingSize(at: bookStart.addingTimeInterval(19.9), price: 104.8))
        #expect(abs(ask.size - 70) < 0.1 && ask.side == .ask)
        // Nothing before the first snapshot, long after the last, at the empty mid, or outside the book.
        #expect(history.restingSize(at: bookStart.addingTimeInterval(-0.1), price: 95) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(200), price: 95) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(1), price: 100) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(1), price: 500) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(1), price: .nan) == nil)
    }

    /// A date holds a fraction that isn't exact, and feeds stamp their books between two milliseconds.
    @Test func aBooksOwnTimeReadsThatBook() {
        let history = OrderBookHistory(bucketSize: 1)
        let books = (0..<2_000).map { i in makeBook(at: Double(i) * 0.4567 + 0.0009, walls: [99: Double(i + 1)]) }
        history.append(contentsOf: books)
        let wrong = books.enumerated().filter { i, book in
            abs((history.restingSize(at: book.time, price: 99)?.size ?? 0) / Double(i + 1) - 1) > 0.002
        }
        #expect(wrong.count == 0)
    }

    @Test func levelsInOneBucketAddUp() throws {
        let history = OrderBookHistory(bucketSize: 10)
        history.append(OrderBookSnapshot(time: bookStart, bids: [.init(price: 88, size: 2), .init(price: 91, size: 3), .init(price: 72, size: 1)],
                                         asks: [.init(price: 111, size: 5)]))
        #expect(abs(try #require(history.restingSize(at: bookStart, price: 90)).size - 5) < 0.02)
    }

    @Test func theBucketSizeDefaultsToTheBooksOwnStep() throws {
        let history = OrderBookHistory()
        #expect(history.bucketSize == nil)
        history.append(makeBook(at: 0, mid: 47_000, step: 10))
        #expect(abs(try #require(history.bucketSize) - 10) < 1e-9)
        let fine = OrderBookHistory()
        fine.append(makeBook(at: 0, mid: 1.25, step: 0.0001))
        #expect(abs(try #require(fine.bucketSize) - 0.0001) < 1e-9)
    }

    @Test func gapsInTheFeedStayEmpty() {
        let history = OrderBookHistory(bucketSize: 1)
        for i in 0..<20 { history.append(makeBook(at: Double(i))) }
        for i in 0..<20 { history.append(makeBook(at: 600 + Double(i))) }
        #expect(history.restingSize(at: bookStart.addingTimeInterval(19.5), price: 95) != nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(300), price: 95) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(601), price: 95) != nil)
        // An explicit limit holds the book for longer.
        let patient = OrderBookHistory(bucketSize: 1, maximumGap: 1_000)
        patient.append(makeBook(at: 0))
        patient.append(makeBook(at: 600))
        #expect(patient.restingSize(at: bookStart.addingTimeInterval(300), price: 95) != nil)
    }

    /// Seconds without anything at price 95 between two times.
    private func empty(_ history: OrderBookHistory, _ from: Double, _ to: Double) -> Double {
        Double(stride(from: from, to: to, by: 0.25).filter { history.restingSize(at: bookStart.addingTimeInterval($0), price: 95) == nil }.count) / 4
    }

    /// Feeds often send two books right after connecting and then settle into a slow rhythm.
    @Test func aSlowFeedHasNoHoleAtTheStart() {
        for first in [0.5, 1.7, 2.1] {
            let history = OrderBookHistory(bucketSize: 1)
            var t = 0.0
            for i in 0..<40 {
                history.append(makeBook(at: t))
                // The newest book stays until about when the next one is due.
                #expect(empty(history, t, t + 18) == 0, "book \(i), first spacing \(first)")
                t += i == 0 ? first : 18.35
            }
            #expect(empty(history, 0, t - 18.35) == 0, "first spacing \(first)")
        }
    }

    @Test func anExplicitGapAppliesFromTheFirstBook() {
        let history = OrderBookHistory(bucketSize: 1, maximumGap: 5)
        history.append(makeBook(at: 0))
        #expect(empty(history, 5, 20) == 15)
        history.append(makeBook(at: 18))
        #expect(empty(history, 0, 5) == 0 && empty(history, 5, 18) == 13)
    }

    /// The budget holds after every append, whatever the books look like, and leaves something to show.
    @Test(arguments: [(256 << 10, 2_048), (300 << 10, 2_048), (512 << 10, 2_048), (1 << 20, 2_048), (4 << 20, 2_048), (256 << 10, 200), (256 << 10, 2)])
    func theBudgetIsAnUpperBound(budget: Int, rows: Int) {
        for gap in [nil, 0.5] as [Double?] {
            let history = OrderBookHistory(bucketSize: 1, maximumGap: gap, memoryBudget: budget)
            var worst = 0, fewest = Int.max
            for i in 0..<900 {
                // Moves, jumps, and now and then a pause.
                history.append(makeBook(at: Double(i + i / 40 * 50), mid: 100_000 + Double(i % 50) + (i % 200 == 199 ? 5_000 : 0), levels: rows / 2))
                let segments = history.allSegments()
                let real = segments.reduce(0) { $0 + $1.storage.buffer.allocatedSize + $1.storage.histogram.byteCount }
                #expect(history.byteCount >= real)
                worst = max(worst, real, history.byteCount)
                if i > 20 { fewest = min(fewest, history.count) }
            }
            #expect(worst <= budget && history.peakByteCount <= budget, "\(worst), \(history.peakByteCount)")
            #expect(fewest >= 8, "\(fewest) snapshots held")
        }
    }

    /// A loop that never returns to the run loop must not keep the buffers it dropped alive.
    @Test func bulkLoadsReleaseWhatTheyDrop() {
        struct Weak { weak var buffer: (any MTLBuffer)? }
        let history = OrderBookHistory(bucketSize: 1, memoryBudget: 1 << 20)
        var seen: [Int64: Weak] = [:]
        autoreleasepool {
            for i in 0..<20_000 {
                history.append(makeBook(at: Double(i), levels: 15))
                if i % 50 == 0 {
                    autoreleasepool { for s in history.allSegments() { seen[s.storage.startMs * 2 + (s.isClosed ? 1 : 0)] = Weak(buffer: s.storage.buffer) } }
                }
            }
            let alive = Set(seen.values.compactMap { $0.buffer.map(ObjectIdentifier.init) }).count
            #expect(seen.count > 30 && alive <= history.allSegments().count, "\(alive) of \(seen.count) alive")
        }
    }

    /// Pauses must not cost a segment, and so a draw, each.
    @Test func manyPausesShareSegments() {
        func segments(_ gap: Double?, _ times: (Int) -> Double) -> Int {
            let history = OrderBookHistory(bucketSize: 1, maximumGap: gap)
            for i in 0..<14_400 { history.append(makeBook(at: times(i), levels: 5)) }
            #expect(history.count == 14_400)
            return history.allSegments().count
        }
        #expect(segments(0.5) { Double($0) } <= 30)
        // Longer runs share one too, as long as they fit.
        #expect(segments(nil) { Double($0 / 100) * 5_000 + Double($0 % 100) } <= 20)
        // Three quick books, then nothing for 18 seconds.
        #expect(segments(nil) { Double($0 / 3) * 18 + Double($0 % 3) * 0.1 } <= 60)
    }

    /// Compares every cell of every level with the snapshots it covers. Returns how many columns it checked.
    private func checkLevels(_ history: OrderBookHistory, _ books: [OrderBookSnapshot]) -> Int {
        var checked = 0, first = 0
        for segment in history.allSegments() {
            // Slots that only mark a pause hold no book.
            let start = Int64((books[first].time.timeIntervalSince1970 * 1_000).rounded())
            var times = Set<Int64>()
            var members: [Int?] = []
            for i in 0..<segment.count {
                let next = first + times.count
                if next < books.count, start + Int64(segment.startMs(i)) == Int64((books[next].time.timeIntervalSince1970 * 1_000).rounded()) {
                    times.insert(Int64(segment.startMs(i)))
                    members.append(next)
                } else {
                    members.append(nil)
                }
            }
            for level in 0..<segment.levelCount {
                for column in 0..<segment.columnCount(level: level) {
                    var expected: [Int: UInt16] = [:]
                    for m in members[(column << level)..<min((column + 1) << level, segment.count)].compactMap({ $0 }) {
                        for l in books[m].bids + books[m].asks {
                            let code = OrderBookHistory.encode(l.size, side: .bid)
                            expected[Int(l.price.rounded())] = max(expected[Int(l.price.rounded())] ?? 0, code)
                        }
                    }
                    for priceLevel in [0, 1, 3] {
                        var coarse: [Int: UInt16] = [:]
                        for (k, v) in expected { coarse[k >> (2 * priceLevel)] = max(coarse[k >> (2 * priceLevel)] ?? 0, v) }
                        let cells = segment.cells(level: level, column: column, priceLevel: priceLevel).mapValues { $0 & 0x7FFF }.filter { $0.value > 0 }
                        if cells != coarse { Issue.record("level \(level) column \(column) price level \(priceLevel)"); return checked }
                        checked += 1
                    }
                }
            }
            first += times.count
        }
        #expect(first == books.count)
        return checked
    }

    /// Every zoom level must hold the largest size of the snapshots and prices it covers, or a wall disappears when zoomed out.
    @Test func coarseLevelsKeepTheLargestSize() throws {
        var rng = BookGenerator(state: 11)
        let history = OrderBookHistory(bucketSize: 1)
        var mid = 100.0
        var books: [OrderBookSnapshot] = []
        for i in 0..<2_500 {
            mid += Double(Int.random(in: -2...2, using: &rng))
            books.append(makeBook(at: Double(i), mid: mid, levels: 12, size: Double.random(in: 0.5...2, using: &rng),
                                  walls: [mid - 5: Double.random(in: 1...500, using: &rng)]))
        }
        history.append(contentsOf: books)
        #expect(checkLevels(history, books) > 10_000)
    }

    /// Runs cut short by a pause rarely hold a power of two of snapshots; the leftovers must reach every level too.
    @Test func coarseLevelsAreCompleteAfterAPause() {
        var rng = BookGenerator(state: 4)
        var books: [OrderBookSnapshot] = []
        for (run, count) in [100, 37, 1, 7, 64, 3].enumerated() {
            for i in 0..<count { books.append(makeBook(at: Double(run) * 10_000 + Double(i), levels: 6, walls: [97: Double.random(in: 2...90, using: &rng)])) }
        }
        let history = OrderBookHistory(bucketSize: 1)
        history.append(contentsOf: books)
        #expect(checkLevels(history, books) > 1_000)
    }

    /// Books that suddenly grow or jump must start a new segment before they outgrow its memory or its price precision.
    @Test func growingAndJumpingBooksStayInsideTheirSegment() {
        func check(_ books: [OrderBookSnapshot], sourceLocation: SourceLocation = #_sourceLocation) {
            let history = OrderBookHistory(bucketSize: 1)
            history.append(contentsOf: books)
            #expect(history.count == books.count, sourceLocation: sourceLocation)
            for segment in history.allSegments() {
                for level in 0..<segment.levelCount {
                    for i in 0..<segment.columnCount(level: level) {
                        let c = segment.column(level: level, i)
                        guard c.rows > 0 else { continue }
                        let end = Int(c.offset) + OrderBookPyramid.cellCount(low: Int(c.low), rows: Int(c.rows))
                        if end > segment.storage.cellCapacity || c.rows > 8_192 || abs(Int(c.low) - segment.storage.referenceBucket) > 16_384 {
                            Issue.record("level \(level) column \(i): \(c), capacity \(segment.storage.cellCapacity)", sourceLocation: sourceLocation)
                            return
                        }
                    }
                }
            }
        }
        check((0..<600).map { makeBook(at: Double($0), mid: 5_000, levels: $0 < 100 ? 2 : 1_000) })
        check((0..<100).map { makeBook(at: Double($0), mid: $0 % 2 == 0 ? 5_000 : 25_000, levels: 1_000) })
        // An empty first book says nothing about the price.
        check([OrderBookSnapshot(time: bookStart, bids: [], asks: [])] + (1..<50).map { makeBook(at: Double($0), mid: 50_000_000) })
    }

    @Test func badLevelsDoNotSpoilTheirBucket() throws {
        let history = OrderBookHistory(bucketSize: 1)
        history.append(OrderBookSnapshot(time: bookStart, bids: [.nan, 5, -3, .infinity, 0].map { OrderBookLevel(price: 99, size: $0) },
                                         asks: [-3, .nan, 7, .infinity].map { OrderBookLevel(price: 101, size: $0) }))
        #expect(abs(try #require(history.restingSize(at: bookStart, price: 99)).size - 5) < 0.02)
        #expect(abs(try #require(history.restingSize(at: bookStart, price: 101)).size - 7) < 0.02)
    }

    @Test func staysWithinTheMemoryBudgetAndDropsTheOldest() {
        let budget = 2 << 20
        let history = OrderBookHistory(bucketSize: 1, memoryBudget: budget)
        for i in 0..<40_000 { history.append(makeBook(at: Double(i))) }
        #expect(history.byteCount <= budget)
        #expect(history.count > 1_000 && history.count < 40_000)
        #expect(history.restingSize(at: bookStart, price: 95) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(39_999), price: 95) != nil)
        #expect(history.timeRange?.upperBound == bookStart.addingTimeInterval(39_999))
    }

    /// Sizes that were dropped must not go on dimming the ones still held.
    @Test func droppedSnapshotsNoLongerSetTheIntensityScale() {
        let history = OrderBookHistory(bucketSize: 1, memoryBudget: 1 << 20)
        func fill(_ range: Range<Int>, size: Double) {
            for i in range {
                history.append(OrderBookSnapshot(time: bookStart.addingTimeInterval(Double(i)), bids: (1...20).map { OrderBookLevel(price: 100 - Double($0), size: size) }, asks: []))
            }
        }
        fill(0..<3_000, size: 5_000)
        #expect(history.view(from: 0, to: .max / 2).scale.high > Float(OrderBookHistory.encode(4_000, side: .bid)))
        fill(3_000..<40_000, size: 1)
        #expect(history.restingSize(at: bookStart, price: 95) == nil)
        #expect(history.view(from: 0, to: .max / 2).scale.high < Float(OrderBookHistory.encode(1.5, side: .bid)))
    }

    /// Frequent short bursts must not each keep a full-size buffer, or the budget would hold minutes instead of hours.
    @Test func shortRunsAreCompacted() {
        let history = OrderBookHistory(bucketSize: 1)
        for run in 0..<50 { for i in 0..<20 { history.append(makeBook(at: Double(run) * 1_000 + Double(i))) } }
        #expect(history.count == 1_000)
        #expect(history.byteCount < 1 << 20)
    }

    @Test func badInputIsIgnoredOrEmpty() throws {
        let history = OrderBookHistory(bucketSize: 1)
        #expect(!history.append(OrderBookSnapshot(time: Date(timeIntervalSince1970: .nan), bids: [], asks: [])))
        #expect(!history.append(OrderBookSnapshot(time: Date(timeIntervalSince1970: .infinity), bids: [], asks: [])))
        #expect(history.isEmpty && history.timeRange == nil)
        let nasty: [OrderBookLevel] = [.init(price: .nan, size: 1), .init(price: 99, size: .nan), .init(price: 98, size: .infinity),
                                       .init(price: 97, size: 0), .init(price: 96, size: -4), .init(price: .infinity, size: 2),
                                       .init(price: 1e300, size: 2), .init(price: -1e300, size: 2)]
        #expect(history.append(OrderBookSnapshot(time: bookStart, bids: nasty, asks: nasty)))
        #expect(history.append(OrderBookSnapshot(time: bookStart.addingTimeInterval(1), bids: [], asks: [])))
        #expect(history.append(OrderBookSnapshot(time: bookStart.addingTimeInterval(2), bids: [.init(price: 99, size: 3)], asks: [])))
        #expect(history.restingSize(at: bookStart, price: 97) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(1.5), price: 99) == nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(2), price: 99)?.side == .bid)
        // Older than, or as old as, the newest: ignored, because written columns never change.
        #expect(!history.append(makeBook(at: 1)))
        #expect(!history.append(makeBook(at: 2)))
        #expect(history.count == 3)
        // Unsorted bulk input is sorted first.
        let bulk = OrderBookHistory(bucketSize: 1)
        bulk.append(contentsOf: [makeBook(at: 5), makeBook(at: 1), makeBook(at: 3)])
        #expect(bulk.count == 3)
        for bucket in [0, -1, Double.nan, .infinity] {
            let h = OrderBookHistory(bucketSize: bucket)
            h.append(makeBook(at: 0))
            #expect(abs((h.bucketSize ?? 0) - 1) < 1e-9)
        }
        // A stray level far away can't stretch the book, and a price jump doesn't either.
        history.append(OrderBookSnapshot(time: bookStart.addingTimeInterval(3), bids: [.init(price: 0.01, size: 1), .init(price: 99, size: 3)],
                                         asks: [.init(price: 101, size: 1), .init(price: 5e8, size: 9)]))
        history.append(makeBook(at: 4, mid: 80_000))
        #expect(history.restingSize(at: bookStart.addingTimeInterval(3.5), price: 99) != nil)
        #expect(history.restingSize(at: bookStart.addingTimeInterval(4), price: 79_999) != nil)
        #expect(history.byteCount < 4 << 20)
        history.removeAll()
        #expect(history.isEmpty && history.byteCount == 0 && history.append(makeBook(at: 0)))
    }

    @Test func appendingWhileReadingIsSafe() async {
        let history = OrderBookHistory(bucketSize: 1, memoryBudget: 1 << 20)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for i in 0..<8_000 { history.append(makeBook(at: Double(i))) } }
            for _ in 0..<3 {
                group.addTask {
                    for i in 0..<8_000 {
                        if let r = history.restingSize(at: bookStart.addingTimeInterval(Double(i)), price: 95) { #expect(abs(r.size - 1) < 0.01) }
                    }
                }
            }
        }
        #expect(history.restingSize(at: bookStart.addingTimeInterval(7_999), price: 95) != nil)
    }
}
