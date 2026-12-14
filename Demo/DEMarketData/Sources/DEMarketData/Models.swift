import Foundation

/// An instrument as the source names it (for Hyperliquid perps, the coin name such as "BTC").
public struct MarketSymbol: Hashable, Sendable, Identifiable, Codable {
    public let id: String
    public var displayName: String

    public init(_ id: String, displayName: String? = nil) {
        self.id = id
        self.displayName = displayName ?? id
    }
}

public enum Interval: String, CaseIterable, Sendable, Codable, Identifiable {
    case m1 = "1m", m3 = "3m", m5 = "5m", m15 = "15m", m30 = "30m"
    case h1 = "1h", h2 = "2h", h4 = "4h", h8 = "8h", h12 = "12h"
    case d1 = "1d"

    public var id: String { rawValue }

    public var seconds: TimeInterval {
        switch self {
        case .m1: 60
        case .m3: 180
        case .m5: 300
        case .m15: 900
        case .m30: 1_800
        case .h1: 3_600
        case .h2: 7_200
        case .h4: 14_400
        case .h8: 28_800
        case .h12: 43_200
        case .d1: 86_400
        }
    }
}

public struct Candle: Sendable, Equatable, Codable {
    public var openTime: Date
    public var closeTime: Date
    public var open: Double
    public var high: Double
    public var low: Double
    public var close: Double
    public var volume: Double
    public var tradeCount: Int

    public init(openTime: Date, closeTime: Date, open: Double, high: Double, low: Double, close: Double, volume: Double, tradeCount: Int = 0) {
        self.openTime = openTime
        self.closeTime = closeTime
        self.open = open
        self.high = high
        self.low = low
        self.close = close
        self.volume = volume
        self.tradeCount = tradeCount
    }
}

public enum TradeSide: String, Sendable, Codable {
    case buy
    case sell
}

public struct Trade: Sendable, Equatable, Codable {
    public var time: Date
    public var price: Double
    public var size: Double
    /// Aggressor side.
    public var side: TradeSide
    public var id: UInt64

    public init(time: Date, price: Double, size: Double, side: TradeSide, id: UInt64) {
        self.time = time
        self.price = price
        self.size = size
        self.side = side
        self.id = id
    }
}

public struct BookLevel: Sendable, Equatable, Codable {
    public var price: Double
    public var size: Double
    public var orders: Int

    public init(price: Double, size: Double, orders: Int) {
        self.price = price
        self.size = size
        self.orders = orders
    }
}

/// A full snapshot of the top of the book (Hyperliquid pushes snapshots, not diffs).
public struct BookUpdate: Sendable, Equatable, Codable {
    public var time: Date
    public var bids: [BookLevel]
    public var asks: [BookLevel]

    public init(time: Date, bids: [BookLevel], asks: [BookLevel]) {
        self.time = time
        self.bids = bids
        self.asks = asks
    }
}
