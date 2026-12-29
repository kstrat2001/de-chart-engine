import Foundation
import Testing
@testable import DEMarketData

@Suite struct ReplayBookTests {
    let btc = MarketSymbol("BTC")

    static func check(_ book: BookUpdate, near price: Double, tick: Double) {
        #expect(book.bids.count == book.asks.count && book.bids.count >= 20)
        #expect(zip(book.bids, book.bids.dropFirst()).allSatisfy { $0.price > $1.price })
        #expect(zip(book.asks, book.asks.dropFirst()).allSatisfy { $0.price < $1.price })
        #expect((book.bids + book.asks).allSatisfy { $0.size > 0 && $0.size.isFinite && $0.orders > 0 })
        // Never crossed, and the last trade lies at the touch.
        #expect(book.bids[0].price <= price && book.asks[0].price >= price)
        #expect(book.asks[0].price - book.bids[0].price <= tick * 3.01)
    }

    @Test func booksFollowThePriceAndPersist() {
        var a = SyntheticBook(price: 47_000, seed: 5), b = SyntheticBook(price: 47_000, seed: 5)
        #expect(a.tick == 5 && SyntheticBook(price: 2_400, seed: 1).tick == 0.2 && SyntheticBook(price: 0.12, seed: 1).tick == 0.00001)
        let time = Date(timeIntervalSince1970: 0)
        var previous: BookUpdate?
        for step in 0..<50 {
            let price = 47_000 + 40 * sin(Double(step) / 5)
            let book = a.next(price: price, time: time)
            #expect(book == b.next(price: price, time: time))
            Self.check(book, near: price, tick: 5)
            if let previous {
                // Orders rest at their price: most levels are the same as a moment ago, but some change.
                let old = Dictionary(uniqueKeysWithValues: (previous.bids + previous.asks).map { ($0.price, $0.size) })
                let shared = (book.bids + book.asks).filter { old[$0.price] != nil }
                let same = shared.filter { abs(old[$0.price]! - $0.size) < 0.25 * $0.size }.count
                #expect(shared.count > 60 && Double(same) > Double(shared.count) * 0.6)
                #expect(book.bids != previous.bids || book.asks != previous.asks)
            }
            previous = book
        }
    }

    @Test func badPricesGiveAnEmptyBook() {
        for price in [Double.nan, .infinity, 0, -5] {
            var book = SyntheticBook(price: price, seed: 1)
            let update = book.next(price: price, time: .distantPast)
            #expect(update.bids.isEmpty && update.asks.isEmpty)
        }
    }

    @Test func withoutPacingEachCandleHasABook() async throws {
        let source = ReplaySource.synthetic(count: 30)
        let candles = source.recordings[btc]!.candles
        var books: [BookUpdate] = []
        for try await book in source.book(btc) { books.append(book) }
        #expect(books.count == 30)
        for (candle, book) in zip(candles, books) {
            Self.check(book, near: candle.close, tick: 5)
            #expect(book.time == candle.closeTime)
        }
        var none = 0
        for try await _ in source.book(MarketSymbol("NOPE")) { none += 1 }
        #expect(none == 0)
    }

    @Test func recordedBooksArePlayedAsTheyAre() async throws {
        let recorded = BookUpdate(time: .distantPast, bids: [BookLevel(price: 1, size: 1, orders: 1)], asks: [])
        let source = ReplaySource(recordings: [btc: .init(candles: ReplaySource.synthetic(count: 3).recordings[btc]!.candles, books: [recorded])])
        var books: [BookUpdate] = []
        for try await book in source.book(btc) { books.append(book) }
        #expect(books == [recorded])
    }

    /// The paced stream quotes around the price the candle stream delivered last, in market time.
    @Test func pacedBooksFollowTheCandleStream() async throws {
        let source = ReplaySource.synthetic(count: 400, seed: 3, speed: 600, historyCount: 5, ticksPerCandle: 10)
        let btc = btc
        let candles = Task {
            var closes: [Double] = []
            for try await candle in source.candles(btc, interval: .m1) { closes.append(candle.close) }
            return closes
        }
        var books: [BookUpdate] = [], latest: [Double] = []
        for try await book in source.book(btc) {
            books.append(book)
            latest.append(source.tape.latest(btc)?.close ?? .nan)
            if books.count == 12 { break }
        }
        candles.cancel()
        #expect(books.count == 12)
        #expect(zip(books, books.dropFirst()).allSatisfy { $0.time <= $1.time })
        #expect(books.last!.time > source.recordings[btc]!.candles[5].openTime)
        // The candle stream may tick once more between the quote and the check, so compare loosely; a frozen or
        // unrelated price would be off by far more after a second of trading.
        for (book, price) in zip(books.dropFirst(2), latest.dropFirst(2)) {
            #expect(abs((book.bids[0].price + book.asks[0].price) / 2 - price) < 150)
        }
        #expect(Set(books.map { $0.bids[0].price }).count > 3)
    }
}
