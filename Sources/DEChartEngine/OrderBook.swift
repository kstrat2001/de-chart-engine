import Foundation

/// One price level of an order book: the total size resting at a price.
public struct OrderBookLevel: Sendable, Equatable {
    public var price: Double
    public var size: Double

    public init(price: Double, size: Double) {
        self.price = price
        self.size = size
    }
}

/// An order book at one moment. The engine knows nothing about exchanges; levels may arrive in any order.
public struct OrderBookSnapshot: Sendable, Equatable {
    public var time: Date
    public var bids: [OrderBookLevel]
    public var asks: [OrderBookLevel]

    public init(time: Date, bids: [OrderBookLevel], asks: [OrderBookLevel]) {
        self.time = time
        self.bids = bids
        self.asks = asks
    }
}
