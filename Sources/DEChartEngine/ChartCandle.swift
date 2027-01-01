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

/// Which series a chart draws. Combine them to overlay a line on candles.
public struct ChartSeries: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let candles = ChartSeries(rawValue: 1 << 0)
    public static let line = ChartSeries(rawValue: 1 << 1)
    public static let candlesAndLine: ChartSeries = [.candles, .line]

    private static let names: [(ChartSeries, String)] = [(.candles, "candles"), (.line, "line")]

    /// Encoded as a list of names, e.g. `["candles", "line"]`.
    public init(from decoder: any Decoder) throws {
        let names = try decoder.singleValueContainer().decode([String].self)
        self = ChartSeries(Self.names.filter { names.contains($0.1) }.map(\.0))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Self.names.filter { contains($0.0) }.map(\.1))
    }
}

/// Colors and sizes for the candle pass. Colors are sRGB RGBA (straight alpha), matching the .bgra8Unorm drawable.
/// Line and glow appearance live in `ChartEffects` so they can be edited and saved as presets.
/// Appearance for the TradingView-style bottom volume histogram.
public struct VolumeStyle: Sendable, Equatable {
    public static let defaultHeightFraction: Float = 0.18
    public static let defaultOpacity: Float = 0.35

    /// Draws the bottom volume histogram when `true` and the "volume" effect is enabled.
    public var enabled: Bool = true
    /// Fraction of the chart height occupied by the tallest visible volume bar (clamped to 0.05...0.5).
    public var heightFraction: Float = VolumeStyle.defaultHeightFraction
    /// Opacity multiplier applied to the volume bars (clamped to 0...1).
    public var opacity: Float = VolumeStyle.defaultOpacity
    /// Optional custom color for bullish volume bars. `nil` inherits `ChartStyle.up`.
    public var upColor: SIMD4<Float>? = nil
    /// Optional custom color for bearish volume bars. `nil` inherits `ChartStyle.down`.
    public var downColor: SIMD4<Float>? = nil

    public init(enabled: Bool = true,
                heightFraction: Float = VolumeStyle.defaultHeightFraction,
                opacity: Float = VolumeStyle.defaultOpacity,
                upColor: SIMD4<Float>? = nil,
                downColor: SIMD4<Float>? = nil) {
        self.enabled = enabled
        self.heightFraction = heightFraction
        self.opacity = opacity
        self.upColor = upColor
        self.downColor = downColor
    }
}

/// Where `ChartView` puts its price and time labels.
public enum ChartAxisPlacement: Sendable, Equatable {
    /// Over the chart, which then fills the whole view.
    case overlay
    /// Beside the chart, so they never cover a candle. Labels of price lines still start over the chart.
    case outside
}

public struct ChartStyle: Sendable, Equatable {
    public var background: SIMD4<Double> = [0.05, 0.06, 0.08, 1]
    public var up: SIMD4<Float> = [0.15, 0.80, 0.55, 1]
    public var down: SIMD4<Float> = [0.93, 0.27, 0.33, 1]
    /// Body width as a fraction of the space each candle gets.
    public var bodyFraction: Float = 0.7
    /// Wick width in points.
    public var wickWidth: Float = 1
    /// Shows the price labels on the right edge of `ChartView`.
    public var showsPriceLabels = true
    /// Shows the time labels along the bottom edge of `ChartView` when the grid is on.
    public var showsTimeLabels = true
    public var axisPlacement = ChartAxisPlacement.overlay
    /// Decimals of the market's prices, for the live price, the crosshair and price lines. `nil` takes them from the newest candle.
    public var priceFractionDigits: Int?
    /// Points at the top left that the tags of price lines keep clear, for a readout the app shows there.
    public var tagTopInset: CGFloat = 0
    /// Shows the interactive crosshair and OHLCV readout in `ChartView` when the "crosshair" effect is enabled.
    public var showsCrosshair = true
    /// Bottom volume histogram appearance.
    public var volume = VolumeStyle()

    public init() {}
}
