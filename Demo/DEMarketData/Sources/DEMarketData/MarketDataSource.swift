import Foundation

/// Read-only market data. Apps depend on this protocol and receive a concrete source
/// (Hyperliquid, replay, ...) from their composition root.
///
/// `candles` first yields recent history, then live updates. An update for a candle
/// that is still open repeats its `openTime`; consumers replace by `openTime`.
public protocol MarketDataSource: Sendable {
    func symbols() async throws -> [MarketSymbol]
    func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error>
    func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error>
    func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error>
}
