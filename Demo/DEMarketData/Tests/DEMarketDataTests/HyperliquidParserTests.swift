import Foundation
import Testing
@testable import DEMarketData

@Suite struct HyperliquidParserTests {
    @Test func parsesCandleSnapshot() throws {
        let json = #"[{"t":1797247800000,"T":1797247859999,"s":"BTC","i":"1m","o":"46901.0","c":"46905.0","h":"46932.0","l":"46882.0","v":"26.98395","n":305},{"t":1797247860000,"T":1797247919999,"s":"BTC","i":"1m","o":"46900.0","c":"46882.0","h":"46914.0","l":"46882.0","v":"2.25664","n":141}]"#
        let candles = try HyperliquidParser.candleSnapshot(from: Data(json.utf8))
        #expect(candles.count == 2)
        #expect(candles[0].openTime == Date(timeIntervalSince1970: 1_797_247_800))
        #expect(candles[0].open == 46901)
        #expect(candles[0].high == 46932)
        #expect(candles[0].low == 46882)
        #expect(candles[0].close == 46905)
        #expect(candles[0].volume == 26.98395)
        #expect(candles[0].tradeCount == 305)
        #expect(candles[1].close == 46882)
    }

    @Test func parsesCandlePushAsObjectOrArray() throws {
        let object = #"{"channel":"candle","data":{"t":1797247980000,"T":1797248039999,"s":"BTC","i":"1m","o":"46899.0","c":"46898.0","h":"46899.0","l":"46898.0","v":"0.12856","n":12}}"#
        let array = #"{"channel":"candle","data":[{"t":1797247980000,"T":1797248039999,"s":"BTC","i":"1m","o":"46899.0","c":"46898.0","h":"46899.0","l":"46898.0","v":"0.12856","n":12}]}"#
        for json in [object, array] {
            guard case .candles(let candles) = try HyperliquidParser.message(from: Data(json.utf8)) else {
                Issue.record("expected candles")
                return
            }
            #expect(candles.count == 1)
            #expect(candles[0].close == 46898)
        }
    }

    @Test func parsesTrades() throws {
        let json = #"{"channel":"trades","data":[{"coin":"BTC","side":"B","px":"46900.5","sz":"0.01","hash":"0x0","time":1797248000123,"tid":123456789,"users":["0xa","0xb"]},{"coin":"BTC","side":"A","px":"46899","sz":"0.5","hash":"0x0","time":1797248000456,"tid":2,"users":["0xa","0xb"]}]}"#
        guard case .trades(let trades) = try HyperliquidParser.message(from: Data(json.utf8)) else {
            Issue.record("expected trades")
            return
        }
        #expect(trades.count == 2)
        #expect(trades[0].side == .buy)
        #expect(trades[0].price == 46900.5)
        #expect(trades[0].id == 123456789)
        #expect(trades[1].side == .sell)
        #expect(trades[1].size == 0.5)
    }

    @Test func parsesBook() throws {
        let json = #"{"channel":"l2Book","data":{"coin":"BTC","time":1797248000000,"levels":[[{"px":"46899","sz":"1.5","n":3},{"px":"46898","sz":"2","n":1}],[{"px":"46900","sz":"0.7","n":2}]]}}"#
        guard case .book(let book) = try HyperliquidParser.message(from: Data(json.utf8)) else {
            Issue.record("expected book")
            return
        }
        #expect(book.bids.map(\.price) == [46899, 46898])
        #expect(book.asks.first == BookLevel(price: 46900, size: 0.7, orders: 2))
    }

    @Test func parsesControlMessages() throws {
        #expect(try HyperliquidParser.message(from: Data(#"{"channel":"pong"}"#.utf8)) == .pong)
        #expect(try HyperliquidParser.message(from: Data(#"{"channel":"subscriptionResponse","data":{"method":"subscribe"}}"#.utf8)) == .subscriptionResponse)
        #expect(try HyperliquidParser.message(from: Data(#"{"channel":"allMids","data":{}}"#.utf8)) == .other(channel: "allMids"))
    }

    @Test func metaSkipsDelisted() throws {
        let json = #"{"universe":[{"szDecimals":5,"name":"BTC","maxLeverage":40},{"szDecimals":1,"name":"MATIC","maxLeverage":20,"isDelisted":true},{"szDecimals":4,"name":"ETH","maxLeverage":25}]}"#
        let symbols = try HyperliquidParser.symbols(fromMeta: Data(json.utf8))
        #expect(symbols.map(\.id) == ["BTC", "ETH"])
    }

    @Test func rejectsBadNumbers() {
        let json = #"[{"t":1,"T":2,"s":"BTC","i":"1m","o":"x","c":"1","h":"1","l":"1","v":"1","n":1}]"#
        #expect(throws: HyperliquidError.invalidNumber("x")) {
            try HyperliquidParser.candleSnapshot(from: Data(json.utf8))
        }
    }

    @Test func websocketURLUsesWSS() {
        #expect(HyperliquidSource().websocketURL?.scheme == "wss")
        #expect(HyperliquidSource().websocketURL?.path == "/ws")
    }
}
