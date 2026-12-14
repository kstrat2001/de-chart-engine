import Foundation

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

    public init(baseURL: URL = HyperliquidSource.mainnet, session: URLSession = .shared, historyCount: Int = 500, usesTrades: Bool = true) {
        self.baseURL = baseURL
        self.session = session
        self.historyCount = historyCount
        self.usesTrades = usesTrades
    }

    var websocketURL: URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.path = "/ws"
        return components.url!
    }

    // MARK: MarketDataSource

    public func symbols() async throws -> [MarketSymbol] {
        try HyperliquidParser.symbols(fromMeta: try await info(["type": "meta"]))
    }

    /// History, then live updates. The forming candle also moves with every trade (coalesced to about a frame),
    /// rolls over at the interval boundary on its own, and is replaced whenever the exchange sends the candle.
    public func candles(_ symbol: MarketSymbol, interval: Interval) -> AsyncThrowingStream<Candle, Error> {
        let usesTrades = usesTrades
        return stream { continuation in
            let merger = LiveCandleMerger(interval: interval) { continuation.yield($0) }
            for candle in try await candleSnapshot(symbol, interval: interval) {
                merger.apply(candle: candle)
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await subscribe(["type": "candle", "coin": symbol.id, "interval": interval.rawValue]) { message in
                        if case .candles(let candles) = message {
                            for candle in candles { merger.apply(candle: candle) }
                        }
                    }
                }
                if usesTrades {
                    // Trades only refine the candle, so a trades failure retries quietly instead of ending the stream.
                    group.addTask {
                        var attempt = 0
                        while !Task.isCancelled {
                            do {
                                try await subscribe(["type": "trades", "coin": symbol.id]) { message in
                                    if case .trades(let trades) = message {
                                        attempt = 0
                                        for trade in trades { merger.apply(trade: trade) }
                                    }
                                }
                            } catch {}
                            attempt += 1
                            try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
                        }
                    }
                    group.addTask {
                        while !Task.isCancelled {
                            let wait = merger.secondsUntilRoll() ?? 1
                            try await Task.sleep(for: .seconds(min(max(wait + 0.01, 0.05), 1)))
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
            try await subscribe(["type": "l2Book", "coin": symbol.id]) { message in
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
    /// TODO: share one connection across subscriptions and reconnect with backoff.
    func subscribe(_ subscription: [String: String], onMessage: (HyperliquidMessage) -> Void) async throws {
        let socket = session.webSocketTask(with: websocketURL)
        socket.resume()
        try await withTaskCancellationHandler {
            let request = try JSONSerialization.data(withJSONObject: ["method": "subscribe", "subscription": subscription])
            try await socket.send(.string(String(decoding: request, as: UTF8.self)))
            // The server drops connections that are silent for 60 s.
            let pinger = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    try? await socket.send(.string(#"{"method":"ping"}"#))
                }
            }
            defer { pinger.cancel() }
            while !Task.isCancelled {
                let frame = try await socket.receive()
                let data: Data
                switch frame {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                guard let message = try? HyperliquidParser.message(from: data) else { continue }
                if case .error(let text) = message { throw HyperliquidSourceError.server(text) }
                onMessage(message)
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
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
}
