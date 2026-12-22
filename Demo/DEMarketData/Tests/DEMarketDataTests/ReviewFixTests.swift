import Foundation
import Testing
@testable import DEMarketData

private let t0 = Date(timeIntervalSince1970: 1_767_225_600)

private func candle(_ minute: Int, close: Double = 100, volume: Double = 1) -> Candle {
    let open = t0.addingTimeInterval(Double(minute) * 60)
    return Candle(openTime: open, closeTime: open.addingTimeInterval(59.999), open: 100, high: max(100, close),
                  low: min(100, close), close: close, volume: volume)
}

private func trade(_ id: UInt64, at seconds: Double, price: Double) -> Trade {
    Trade(time: t0.addingTimeInterval(seconds), price: price, size: 1, side: .buy, id: id)
}

/// Collects emitted candles from any thread.
private final class Emissions: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Candle] = []
    func add(_ c: Candle) { lock.withLock { items.append(c) } }
    var all: [Candle] { lock.withLock { items } }
}

@Suite struct LiveCandleMergerTests {
    @Test func authoritativeCandleDropsAPendingFlush() async throws {
        let out = Emissions()
        let merger = LiveCandleMerger(interval: .m1, flushDelay: .milliseconds(40)) { out.add($0) }
        merger.apply(candle: candle(0))
        merger.apply(trade: trade(1, at: 10, price: 105))
        merger.apply(candle: candle(0, close: 101, volume: 3))
        try await Task.sleep(for: .milliseconds(150))
        #expect(out.all.map(\.close) == [100, 101])
    }

    @Test func flushStillEmitsWithoutAnAuthoritativeCandle() async throws {
        let out = Emissions()
        let merger = LiveCandleMerger(interval: .m1, flushDelay: .milliseconds(20)) { out.add($0) }
        merger.apply(candle: candle(0))
        merger.apply(trade: trade(1, at: 10, price: 105))
        try await Task.sleep(for: .milliseconds(120))
        #expect(out.all.map(\.close) == [100, 105])
    }

    @Test func cancelStopsAPendingFlush() async throws {
        let out = Emissions()
        let merger = LiveCandleMerger(interval: .m1, flushDelay: .milliseconds(40)) { out.add($0) }
        merger.apply(candle: candle(0))
        merger.apply(trade: trade(1, at: 10, price: 105))
        merger.cancel()
        merger.apply(trade: trade(2, at: 11, price: 106))
        try await Task.sleep(for: .milliseconds(150))
        #expect(out.all.count == 1)
    }

    @Test func concurrentUpdatesAreEmittedInOrder() async throws {
        let out = Emissions()
        let merger = LiveCandleMerger(interval: .m1, flushDelay: .milliseconds(1)) { out.add($0) }
        merger.apply(candle: candle(0))
        await withTaskGroup(of: Void.self) { group in
            for i in 1...200 {
                group.addTask { merger.apply(trade: trade(UInt64(i), at: 5, price: 100 + Double(i % 7))) }
                if i % 10 == 0 { group.addTask { merger.apply(candle: candle(0, close: 100, volume: Double(i))) } }
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        // Every emission is the builder's state at that moment, so candle open times never go backwards
        // and the last emission matches the final state.
        let times = out.all.map(\.openTime)
        #expect(zip(times.dropFirst(), times).allSatisfy { $0 >= $1 })
        #expect(out.all.last == merger.current)
    }

    @Test func staleRollLeavesTheCandleAloneAndTheLoopWaitsASecond() {
        var builder = LiveCandleBuilder(interval: .m1)
        builder.apply(candle: candle(0))
        let later = t0.addingTimeInterval(10 * 60)
        #expect(builder.roll(now: later) == nil)
        #expect((builder.secondsUntilRoll(now: later) ?? 0) < 0)
    }
}

@Suite struct HyperliquidParserEdgeTests {
    @Test func rejectsNonFiniteNumbers() {
        for bad in ["NaN", "inf", "-inf", "infinity"] {
            let json = #"{"channel":"candle","data":{"t":0,"T":1,"s":"BTC","i":"1m","o":"\#(bad)","c":"1","h":"1","l":"1","v":"1","n":1}}"#
            #expect(throws: HyperliquidError.invalidNumber(bad), "\(bad)") { try HyperliquidParser.message(from: Data(json.utf8)) }
        }
    }

    @Test func rejectsUnknownTradeSides() {
        let json = #"{"channel":"trades","data":[{"coin":"BTC","side":"X","px":"1","sz":"1","time":0,"hash":"0x0","tid":1}]}"#
        #expect(throws: HyperliquidError.invalidSide("X")) { try HyperliquidParser.message(from: Data(json.utf8)) }
    }

    @Test func malformedFramesThrow() {
        #expect(throws: (any Error).self) { try HyperliquidParser.message(from: Data("not json".utf8)) }
        #expect(throws: (any Error).self) { try HyperliquidParser.message(from: Data(#"{"channel":"candle","data":{}}"#.utf8)) }
    }

    @Test func websocketURLIsOptionalAndCorrect() {
        #expect(HyperliquidSource().websocketURL?.absoluteString == "wss://api.hyperliquid.xyz/ws")
        #expect(HyperliquidSource(baseURL: URL(string: "http://localhost:8080")!).websocketURL?.scheme == "ws")
    }
}
