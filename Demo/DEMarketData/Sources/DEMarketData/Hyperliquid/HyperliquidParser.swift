import Foundation

public enum HyperliquidError: Error, Equatable {
    case http(status: Int)
    case invalidNumber(String)
    case invalidResponse
    case invalidSide(String)
}

/// One decoded websocket message.
public enum HyperliquidMessage: Sendable, Equatable {
    case candles([Candle])
    case trades([Trade])
    case book(BookUpdate)
    case pong
    case subscriptionResponse
    case error(String)
    case other(channel: String)
}

/// Pure decoding of Hyperliquid info and websocket payloads, kept separate so it can be unit tested.
public enum HyperliquidParser {
    struct RawCandle: Decodable {
        let t: Int64
        let T: Int64
        let o: String
        let c: String
        let h: String
        let l: String
        let v: String
        let n: Int
    }

    struct RawTrade: Decodable {
        let side: String
        let px: String
        let sz: String
        let time: Int64
        let tid: UInt64
    }

    struct RawLevel: Decodable {
        let px: String
        let sz: String
        let n: Int
    }

    struct RawBook: Decodable {
        let levels: [[RawLevel]]
        let time: Int64
    }

    struct RawMeta: Decodable {
        struct Asset: Decodable {
            let name: String
            let isDelisted: Bool?
        }
        let universe: [Asset]
    }

    struct Channel: Decodable { let channel: String }
    struct Envelope<T: Decodable>: Decodable { let data: T }

    /// Hyperliquid's docs describe candle pushes as `Candle[]`; the live feed sends one object. Accept both.
    enum OneOrMany<T: Decodable>: Decodable {
        case many([T])
        init(from decoder: any Decoder) throws {
            if let many = try? [T](from: decoder) {
                self = .many(many)
            } else {
                self = .many([try T(from: decoder)])
            }
        }
        var values: [T] { if case .many(let v) = self { v } else { [] } }
    }

    static func number(_ s: String) throws -> Double {
        guard let value = Double(s), value.isFinite else { throw HyperliquidError.invalidNumber(s) }
        return value
    }

    static func side(_ s: String) throws -> TradeSide {
        switch s {
        case "B": return .buy
        case "A": return .sell
        default: throw HyperliquidError.invalidSide(s)
        }
    }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    static func candle(_ r: RawCandle) throws -> Candle {
        Candle(openTime: date(r.t), closeTime: date(r.T),
               open: try number(r.o), high: try number(r.h), low: try number(r.l), close: try number(r.c),
               volume: try number(r.v), tradeCount: r.n)
    }

    static func trade(_ r: RawTrade) throws -> Trade {
        Trade(time: date(r.time), price: try number(r.px), size: try number(r.sz),
              side: try side(r.side), id: r.tid)
    }

    static func book(_ r: RawBook) throws -> BookUpdate {
        func levels(_ i: Int) throws -> [BookLevel] {
            guard r.levels.indices.contains(i) else { return [] }
            return try r.levels[i].map { BookLevel(price: try number($0.px), size: try number($0.sz), orders: $0.n) }
        }
        return BookUpdate(time: date(r.time), bids: try levels(0), asks: try levels(1))
    }

    /// Response of `POST /info {"type":"candleSnapshot", ...}`.
    public static func candleSnapshot(from data: Data) throws -> [Candle] {
        try JSONDecoder().decode([RawCandle].self, from: data).map(candle)
    }

    /// Response of `POST /info {"type":"meta"}`. Delisted assets are dropped.
    public static func symbols(fromMeta data: Data) throws -> [MarketSymbol] {
        try JSONDecoder().decode(RawMeta.self, from: data).universe
            .filter { $0.isDelisted != true }
            .map { MarketSymbol($0.name) }
    }

    /// One websocket text frame.
    public static func message(from data: Data) throws -> HyperliquidMessage {
        let decoder = JSONDecoder()
        let channel = try decoder.decode(Channel.self, from: data).channel
        switch channel {
        case "candle":
            return .candles(try decoder.decode(Envelope<OneOrMany<RawCandle>>.self, from: data).data.values.map(candle))
        case "trades":
            return .trades(try decoder.decode(Envelope<[RawTrade]>.self, from: data).data.map(trade))
        case "l2Book":
            return .book(try book(decoder.decode(Envelope<RawBook>.self, from: data).data))
        case "pong":
            return .pong
        case "subscriptionResponse":
            return .subscriptionResponse
        case "error":
            let text = (try? decoder.decode(Envelope<String>.self, from: data).data) ?? "unknown error"
            return .error(text)
        default:
            return .other(channel: channel)
        }
    }
}
