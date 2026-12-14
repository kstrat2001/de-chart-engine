import Foundation

/// One OHLCV bar as the engine sees it. The engine knows nothing about exchanges or networking.
public struct ChartCandle: Sendable, Equatable {
    public var time: Date
    public var open: Double
    public var high: Double
    public var low: Double
    public var close: Double
    public var volume: Double

    public init(time: Date, open: Double, high: Double, low: Double, close: Double, volume: Double = 0) {
        self.time = time
        self.open = open
        self.high = high
        self.low = low
        self.close = close
        self.volume = volume
    }
}

/// Colors and sizes for the candle pass. Colors are linear RGBA.
public struct ChartStyle: Sendable, Equatable {
    public var background: SIMD4<Double> = [0.05, 0.06, 0.08, 1]
    public var up: SIMD4<Float> = [0.15, 0.80, 0.55, 1]
    public var down: SIMD4<Float> = [0.93, 0.27, 0.33, 1]
    /// Body width as a fraction of the space each candle gets.
    public var bodyFraction: Float = 0.7
    /// Wick width in points.
    public var wickWidth: Float = 1

    public init() {}
}
