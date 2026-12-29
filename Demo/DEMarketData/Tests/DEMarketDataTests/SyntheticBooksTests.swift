import Foundation
import Testing
@testable import DEMarketData

@Suite struct SyntheticBooksTests {
    private func source(count: Int = 200, speed: Double = 0, history: Int = 0) -> ReplaySource {
        .synthetic(count: count, seed: 7, speed: speed, historyCount: history, ticksPerCandle: 40, booksPerCandle: 10)
    }

    private func books(_ source: ReplaySource, limit: Int = .max) async throws -> [BookUpdate] {
        var result: [BookUpdate] = []
        for try await book in source.book(MarketSymbol("BTC")) {
            result.append(book)
            if result.count == limit { break }
        }
        return result
    }

    @Test func booksAreOrderedUncrossedAndFollowTheCandles() async throws {
        let source = source()
        let candles = try #require(source.recordings[MarketSymbol("BTC")]).candles
        let books = try await books(source)
        #expect(books.count == 2_000)
        for (i, book) in books.enumerated() {
            let candle = candles[i / 10]
            guard book.bids.count == 100, book.asks.count == 100, book.time >= candle.openTime, book.time <= candle.closeTime,
                  book.bids[0].price < book.asks[0].price,
                  zip(book.bids, book.bids.dropFirst()).allSatisfy({ $0.price > $1.price }),
                  zip(book.asks, book.asks.dropFirst()).allSatisfy({ $0.price < $1.price }),
                  (book.bids + book.asks).allSatisfy({ $0.size > 0 && $0.size.isFinite && $0.orders > 0 }) else {
                Issue.record("book \(i)")
                return
            }
            let mid = (book.bids[0].price + book.asks[0].price) / 2
            if mid < candle.low - 10 || mid > candle.high + 10 { Issue.record("book \(i) at \(mid) is outside its candle"); return }
        }
        #expect(zip(books, books.dropFirst()).allSatisfy { $0.time < $1.time })
        let again = try await self.books(source)
        #expect(books == again)
    }

    /// Walls of each kind must show in the books: one that holds, one eaten at the touch, one pulled before it.
    @Test func wallsHoldGetEatenAndGetPulled() throws {
        let candles = try #require(source(count: 600).recordings[MarketSymbol("BTC")]).candles
        let synthetic = SyntheticBooks(candles: candles)
        let books = Array(synthetic)
        func size(_ level: Int, _ book: Int) -> Double {
            guard books.indices.contains(book) else { return 0 }
            let price = Double(level) * synthetic.step
            return (books[book].bids + books[book].asks).first { abs($0.price - price) < synthetic.step / 2 }?.size ?? 0
        }
        var seen: [String: Int] = [:]
        for wall in synthetic.plannedWalls() where wall.from > 0 {
            let grown = ((wall.from + 7) * 10..<(wall.until - 2) * 10).map { size(wall.level, $0) }.max() ?? 0
            if grown > wall.size * 0.9 { seen["\(wall.ending) grows", default: 0] += 1 }
            if size(wall.level, (wall.until + 1) * 10) < wall.size * 0.5 { seen["\(wall.ending) ends", default: 0] += 1 }
        }
        for ending in SyntheticBooks.Ending.allCases {
            #expect(seen["\(ending) grows"] ?? 0 > 0 && seen["\(ending) ends"] ?? 0 > 0, "\(ending): \(seen)")
        }
    }

    @Test func historyComesAtOnceAndTheRestIsPaced() async throws {
        // One candle takes 0.2 s: 50 history candles bring 500 books at once, the next 20 books take 0.4 s.
        let start = ContinuousClock.now
        let books = try await books(source(speed: 300, history: 50), limit: 520)
        let elapsed = (ContinuousClock.now - start) / .seconds(1)
        #expect(books.count == 520)
        #expect(elapsed > 0.35, "\(elapsed)")
        #expect(try await self.books(.synthetic(count: 10)).isEmpty)
    }

    @Test func recordedBooksWinOverSyntheticOnes() async throws {
        let recorded = BookUpdate(time: Date(timeIntervalSince1970: 5), bids: [BookLevel(price: 1, size: 1, orders: 1)], asks: [])
        let btc = MarketSymbol("BTC")
        var recording = try #require(source().recordings[btc])
        recording.books = [recorded]
        let replay = ReplaySource(recordings: [btc: recording], booksPerCandle: 10)
        #expect(try await books(replay) == [recorded])
    }

    /// At a longer interval the history is longer and its books are fewer, but those are the same ones.
    @Test func booksStartWithTheHistoryOfTheInterval() async throws {
        let btc = MarketSymbol("BTC")
        let all = try await books(source(count: 400))
        let source = source(count: 400, speed: 600, history: 30)
        var result: [BookUpdate] = []
        for try await book in source.book(btc, interval: .m5) {
            result.append(book)
            if result.count == 305 { break }
        }
        #expect(Array(result.prefix(300)) == (0..<300).map { all[$0 * 5] })
        #expect(Array(result.suffix(5)) == Array(all[1_500..<1_505]))
        var last: Candle?
        for try await candle in source.candles(btc, interval: .m5) {
            last = candle
            if candle.openTime >= result[299].time.addingTimeInterval(-300) { break }
        }
        #expect(last != nil)
    }

    /// Playback wants the whole recording at once: the same books as the replay, thinned evenly when there are too many.
    @Test func recordedBooksCoverTheRecordingWithinALimit() async throws {
        let btc = MarketSymbol("BTC"), source = source(speed: 60, history: 20)
        let all = Array(source.recordedBooks(btc))
        #expect(all == (try await books(self.source())))
        for (limit, count) in [(2_000, 2_000), (1_999, 1_000), (300, 286), (1, 1)] {
            let some = Array(source.recordedBooks(btc, limit: limit)), stride = (2_000 + limit - 1) / limit
            #expect(some.count == count && some == Swift.stride(from: 0, to: 2_000, by: stride).map { all[$0] }, "limit \(limit)")
        }
        #expect(Array(source.recordedBooks(MarketSymbol("X"))).isEmpty)
        #expect(Array(ReplaySource.synthetic(count: 10).recordedBooks(btc)).isEmpty)
        var recording = try #require(source.recordings[btc])
        recording.books = Array(all[..<9])
        let recorded = ReplaySource(recordings: [btc: recording], booksPerCandle: 10)
        #expect(Array(recorded.recordedBooks(btc)) == Array(all[..<9]))
        #expect(Array(recorded.recordedBooks(btc, limit: 5)) == [0, 2, 4, 6, 8].map { all[$0] })
    }
}
