import Foundation
import os

private let log = Logger(subsystem: "DEMarketData", category: "Hyperliquid")

/// Read-only Hyperliquid market data: the public info endpoint for snapshots and the
/// public websocket for live updates. No keys, no signing, no trading.
public struct HyperliquidSource: MarketDataSource {
    /// Hyperliquid's public mainnet API.
    public static let mainnet = URL(string: "https://api.hyperliquid.xyz")!

    public let baseURL: URL
    public let session: URLSession
    /// How many candles of history to request before switching to live updates.
    public let historyCount: Int
    /// Update the forming candle from the trades stream between candle messages (see `LiveCandleBuilder`).
    public let usesTrades: Bool
    /// Rounds book prices to 2...5 significant figures. The book always has 20 levels a side, so coarser prices reach
    /// further from the middle. `nil` keeps the exchange's own price step.
    public let bookSignificantFigures: Int?

    public init(baseURL: URL = HyperliquidSource.mainnet, session: URLSession = .shared, historyCount: Int = 500, usesTrades: Bool = true,
                livenessTimeout: TimeInterval = 75, bookSignificantFigures: Int? = nil) {
        self.bookSignificantFigures = bookSignificantFigures
        self.baseURL = baseURL
        self.session = session
        self.historyCount = historyCount
        self.usesTrades = usesTrades
        self.livenessTimeout = livenessTimeout
    }

    /// The websocket endpoint for baseURL, or nil if baseURL can't form one.
    var websocketURL: URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.path = "/ws"
        return components.url
    }

    /// How long a websocket may go without any frame (including pongs) before it is treated as dead and reconnected.
    public var livenessTimeout: TimeInterval = 75

    // MARK: MarketDataSource

    public func symbols() async throws -> [MarketSymbol] {
        try HyperliquidParser.symbols(fromMeta: try await info(["type": "meta"]))
    }

    /// History, then live updates. The forming candle also moves with every trade (coalesced to about a frame),
    /// rolls over at the interval boundary on its own, and is replaced whenever the exchange sends the candle.
    public func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> {
        let usesTrades = usesTrades
        let livenessTimeout = livenessTimeout
        return stream { continuation in
            let merger = LiveCandleMerger(interval: interval) { continuation.yield($0) }
            defer { merger.cancel() }
            // Subscribe first and buffer live candles while the REST snapshot loads, so nothing between the
            // snapshot and the subscription is lost. Buffered candles are applied after the snapshot.
            let buffer = CandleBuffer()
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await subscribe(["type": "candle", "coin": symbol.id, "interval": interval.rawValue],
                                        livenessTimeout: livenessTimeout) { message in
                        if case .candles(let candles) = message {
                            for candle in candles { buffer.receive(candle, merger: merger) }
                        }
                    }
                }
                do {
                    let snapshot = try await candleSnapshot(symbol, interval: interval)
                    buffer.applySnapshot(snapshot, merger: merger)
                } catch {
                    group.cancelAll()
                    throw error
                }
                if usesTrades {
                    // Trades only refine the candle, so a trades failure retries quietly instead of ending the stream.
                    group.addTask {
                        var attempt = 0
                        while !Task.isCancelled {
                            do {
                                try await subscribe(["type": "trades", "coin": symbol.id], livenessTimeout: livenessTimeout) { message in
                                    if case .trades(let trades) = message {
                                        attempt = 0
                                        for trade in trades { merger.apply(trade: trade) }
                                    }
                                }
                            } catch {}
                            attempt += 1
                            try await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
                        }
                    }
                    group.addTask {
                        while !Task.isCancelled {
                            let wait = merger.secondsUntilRoll() ?? 1
                            // Overdue but not rolled (no candle yet, or the feed is stale beyond maxClockGap): check once a second.
                            let delay = wait < 0 ? 1 : min(max(wait + 0.01, 0.05), 1)
                            try await Task.sleep(for: .seconds(delay))
                            merger.roll()
                        }
                    }
                }
                _ = try await group.next()
                group.cancelAll()
            }
        }
    }

    public func trades(_ symbol: MarketSymbol) -> AsyncThrowingStream<Trade, Error> {
        stream { continuation in
            try await subscribe(["type": "trades", "coin": symbol.id]) { message in
                if case .trades(let trades) = message {
                    for trade in trades { continuation.yield(trade) }
                }
            }
        }
    }

    public func book(_ symbol: MarketSymbol) -> AsyncThrowingStream<BookUpdate, Error> {
        stream { continuation in
            var subscription: [String: any Sendable] = ["type": "l2Book", "coin": symbol.id]
            if let figures = bookSignificantFigures { subscription["nSigFigs"] = figures }
            try await subscribe(subscription) { message in
                if case .book(let update) = message { continuation.yield(update) }
            }
        }
    }

    // MARK: Info endpoint

    public func candleSnapshot(_ symbol: MarketSymbol, interval: Interval, end: Date = .now) async throws -> [Candle] {
        let endMs = Int64(end.timeIntervalSince1970 * 1000)
        let startMs = endMs - Int64(Double(historyCount) * interval.seconds * 1000)
        let body: [String: Any] = [
            "type": "candleSnapshot",
            "req": ["coin": symbol.id, "interval": interval.rawValue, "startTime": startMs, "endTime": endMs],
        ]
        return try HyperliquidParser.candleSnapshot(from: try await info(body))
    }

    func info(_ body: [String: Any]) async throws -> Data {
        var request = URLRequest(url: baseURL.appending(path: "info"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HyperliquidError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw HyperliquidError.http(status: http.statusCode) }
        return data
    }

    // MARK: Websocket

    /// Opens one websocket for one subscription and delivers decoded messages until cancelled or closed.
    /// Pings every 30 s; if nothing (not even a pong) arrives for livenessTimeout seconds, the connection is
    /// treated as dead and an error ends it so the caller reconnects.
    /// TODO: share one connection across subscriptions and reconnect with backoff.
    func subscribe(_ subscription: [String: any Sendable], livenessTimeout: TimeInterval = 75,
                   onMessage: (HyperliquidMessage) -> Void) async throws {
        guard let url = websocketURL else { throw HyperliquidError.invalidResponse }
        let socket = session.webSocketTask(with: url)
        socket.resume()
        let activity = OSAllocatedUnfairLock(initialState: Date())
        try await withTaskCancellationHandler {
            let request = try JSONSerialization.data(withJSONObject: ["method": "subscribe", "subscription": subscription])
            try await socket.send(.string(String(decoding: request, as: UTF8.self)))
            // The server drops connections that are silent for 60 s.
            let pinger = Task {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(30))
                    if Date().timeIntervalSince(activity.withLock { $0 }) > livenessTimeout {
                        log.error("websocket silent for over \(livenessTimeout, format: .fixed(precision: 0)) s; reconnecting")
                        socket.cancel(with: .goingAway, reason: nil)
                        return
                    }
                    do {
                        try await socket.send(.string(#"{"method":"ping"}"#))
                    } catch {
                        if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) }
                        return
                    }
                }
            }
            defer { pinger.cancel() }
            while !Task.isCancelled {
                let frame: URLSessionWebSocketTask.Message
                do {
                    frame = try await socket.receive()
                } catch {
                    if !Task.isCancelled, Date().timeIntervalSince(activity.withLock { $0 }) > livenessTimeout {
                        throw HyperliquidSourceError.timedOut
                    }
                    throw error
                }
                activity.withLock { $0 = Date() }
                let data: Data
                switch frame {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                do {
                    let message = try HyperliquidParser.message(from: data)
                    if case .error(let text) = message { throw HyperliquidSourceError.server(text) }
                    onMessage(message)
                } catch let error as HyperliquidSourceError {
                    throw error
                } catch {
                    log.error("dropping undecodable websocket frame: \(String(describing: error), privacy: .public)")
                    continue
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    /// Holds live candles that arrive before the REST snapshot has been applied.
    final class CandleBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [Candle]? = []

        func receive(_ candle: Candle, merger: LiveCandleMerger) {
            lock.lock(); defer { lock.unlock() }
            if pending != nil { pending?.append(candle) } else { merger.apply(candle: candle) }
        }

        func applySnapshot(_ snapshot: [Candle], merger: LiveCandleMerger) {
            lock.lock(); defer { lock.unlock() }
            for candle in snapshot { merger.apply(candle: candle) }
            for candle in pending ?? [] { merger.apply(candle: candle) }
            pending = nil
        }
    }

    private func stream<T: Sendable>(_ body: @escaping @Sendable (AsyncThrowingStream<T, Error>.Continuation) async throws -> Void) -> AsyncThrowingStream<T, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await body(continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Task.isCancelled ? nil : error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

public enum HyperliquidSourceError: Error, Equatable {
    case server(String)
    case timedOut
}
