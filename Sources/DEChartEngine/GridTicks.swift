import Foundation

/// Tick math for chart grids and axis labels. Pure functions, no rendering.
/// The grid lines and the axis labels both come from here, so they always line up.
public enum GridTicks {
    // MARK: Price

    public struct PriceTick: Sendable, Equatable {
        public var value: Double
        /// Every fifth step (every second for 5×10ⁿ steps), so majors land on round numbers.
        public var isMajor: Bool
    }

    public struct PriceAxis: Sendable, Equatable {
        /// 1, 2 or 5 times a power of ten.
        public var step: Double
        public var fractionDigits: Int
        public var ticks: [PriceTick]

        /// The label for a tick, with just enough decimals for the step.
        public func label(_ value: Double) -> String {
            value.formatted(.number.precision(.fractionLength(fractionDigits)))
        }
    }

    /// The "nice" step (1, 2 or 5 × 10ⁿ) closest to dividing `span` into `targetCount` intervals.
    public static func niceStep(span: Double, targetCount: Int) -> Double {
        guard span > 0, span.isFinite, targetCount > 0 else { return 1 }
        let raw = span / Double(targetCount)
        let base = pow(10, floor(log10(raw)))
        let f = raw / base
        // Thresholds are geometric midpoints between 1, 2, 5 and 10.
        let mantissa: Double = f < 2.0.squareRoot() ? 1 : f < 10.0.squareRoot() ? 2 : f < 50.0.squareRoot() ? 5 : 10
        return mantissa * base
    }

    /// Price ticks inside `min`...`max`, aiming for about `targetCount` of them.
    public static func priceAxis(min: Double, max: Double, targetCount: Int) -> PriceAxis {
        let step = niceStep(span: max - min, targetCount: targetCount)
        let exponent = floor(log10(step) + 1e-9)
        let mantissa = (step / pow(10, exponent)).rounded()
        let majorEvery = mantissa == 5 ? 2 : 5
        let digits = Swift.max(0, Int(-exponent))
        let kLo = ceil(min / step - 1e-9)
        let kHi = floor(max / step + 1e-9)
        guard kLo.isFinite, kHi.isFinite, kHi >= kLo, kHi - kLo < 400 else {
            return PriceAxis(step: step, fractionDigits: digits, ticks: [])
        }
        // Int(Double) traps outside Int's range (huge prices with a tiny step).
        guard kLo >= -9.2e18, kHi <= 9.2e18 else { return PriceAxis(step: step, fractionDigits: digits, ticks: []) }
        let ticks = (Int(kLo)...Int(kHi)).map { PriceTick(value: Double($0) * step, isMajor: $0 % majorEvery == 0) }
        return PriceAxis(step: step, fractionDigits: digits, ticks: ticks)
    }

    /// The decimals needed to write `value` in full, or `nil` if 8 are not enough (a computed value).
    public static func decimals(of value: Double) -> Int? {
        guard value.isFinite else { return nil }
        var scaled = abs(value)
        for digits in 0...8 {
            if abs(scaled - scaled.rounded()) <= Swift.max(1e-6, scaled.ulp * 4) { return digits }
            scaled = abs(value) * pow(10, Double(digits + 1))
        }
        return nil
    }

    /// Decimals for a market's prices: as set in the style, else what the newest candle needs, and never fewer than the axis.
    static func priceDigits(style: ChartStyle, candle: ChartCandle?, axisDigits: Int) -> Int {
        let own = style.priceFractionDigits ?? candle.flatMap { c in
            [c.open, c.high, c.low, c.close].reduce(0 as Int?) { most, price in
                guard let most, let digits = decimals(of: price) else { return nil }
                return Swift.max(most, digits)
            }
        }
        // The formatter's own limit is far higher, but nobody can read that.
        return Swift.min(Swift.max(own ?? 0, axisDigits, 0), 20)
    }

    // MARK: Time

    public struct TimeTick: Sendable, Equatable {
        /// Position in candle-index units, at the center of the candle that opens at `date`.
        public var index: Double
        public var date: Date
        /// An hour, day or month boundary, depending on the step.
        public var isMajor: Bool
        public var label: String
    }

    public struct TimeAxis: Sendable, Equatable {
        public var step: TimeInterval
        public var ticks: [TimeTick]
    }

    /// Candidate steps: seconds, minutes, hours, days, one and two weeks.
    public static let timeSteps: [TimeInterval] = [
        1, 5, 15, 30, 60, 300, 900, 1800, 3600, 7200, 14400, 21600, 43200, 86400, 172_800, 604_800, 1_209_600,
    ]

    /// Candidate steps beyond two weeks, in calendar months.
    public static let monthSteps = [1, 3, 6, 12, 24, 60, 120]

    /// Daily candles start at midnight UTC. In local time they would get the date before or a start in the middle of the day.
    static func isDaily(_ candle: ChartCandle, interval: TimeInterval) -> Bool {
        interval >= 86400 && candle.time.timeIntervalSince1970.truncatingRemainder(dividingBy: 86400) == 0
    }

    /// Median spacing between candles around `index`, in seconds. `nil` when it can't be determined.
    public static func sampleInterval(of candles: [ChartCandle], near index: Int) -> TimeInterval? {
        guard candles.count >= 2 else { return nil }
        let lo = Swift.max(1, index - 32)
        let hi = Swift.min(candles.count - 1, index + 32)
        guard lo <= hi else { return nil }
        let gaps = (lo...hi).map { candles[$0].time.timeIntervalSince(candles[$0 - 1].time) }.filter { $0 > 0 }.sorted()
        return gaps.isEmpty ? nil : gaps[gaps.count / 2]
    }

    /// Time ticks for the visible index range `lo`..`hi`, at boundaries that suit the zoom level.
    /// Steps grow with zoom-out so labels stay at least `minSpacing` points apart (a little less for quarters and leap years).
    public static func timeAxis(candles: [ChartCandle], lo: Double, hi: Double, widthPoints: Double,
                                minSpacing: Double = 90, timeZone: TimeZone = .current) -> TimeAxis? {
        guard candles.count >= 2, hi > lo, widthPoints > 0 else { return nil }
        let a = Swift.min(Swift.max(Int(((lo + hi) / 2).rounded(.down)), 0), candles.count - 1)
        guard let dt = sampleInterval(of: candles, near: a) else { return nil }
        let pointsPerIndex = widthPoints / (hi - lo)
        let minStep = Swift.max(dt, minSpacing / pointsPerIndex * dt)
        let timeZone = isDaily(candles[a], interval: dt) ? .gmt : timeZone

        let anchor = candles[a].time.timeIntervalSince1970
        func time(at index: Double) -> Double { anchor + (index - 0.5 - Double(a)) * dt }
        func index(at time: Double) -> Double { Double(a) + 0.5 + (time - anchor) / dt }

        let tLo = time(at: lo), tHi = time(at: hi)
        guard let step = timeSteps.first(where: { $0 >= minStep }) else {
            return monthAxis(from: tLo, to: tHi, minStep: minStep, timeZone: timeZone, index: index)
        }
        let shift = step >= 604_800 ? 4 * 86400.0 : 0 // the epoch is a Thursday; weeks start on Monday
        // Local-time offset per instant, so ticks stay on local boundaries on both sides of a DST change.
        func offset(at t: Double) -> Double { Double(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: t))) }
        // UTC time of local tick k, correcting the offset once in case the first guess crossed a DST change.
        func utc(of k: Int) -> (t: Double, offset: Double) {
            let local = Double(k) * step + shift
            var o = offset(at: local - offset(at: (tLo + tHi) / 2))
            o = offset(at: local - o)
            return (local - o, o)
        }
        let kLo = ceil((tLo + offset(at: tLo) - shift) / step)
        let kHi = floor((tHi + offset(at: tHi) - shift) / step)
        guard kLo.isFinite, kHi.isFinite, kHi >= kLo, kHi - kLo < 400, kLo >= -9.2e18, kHi <= 9.2e18 else {
            return TimeAxis(step: step, ticks: [])
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let majorStep: TimeInterval = step < 60 ? 60 : step < 3600 ? (step <= 60 ? 300 : 3600) : step < 86400 ? 86400 : 0

        let ticks = (Int(kLo)...Int(kHi)).map { k -> TimeTick in
            let (t, offset) = utc(of: k)
            let date = Date(timeIntervalSince1970: t)
            var isMajor = false
            if majorStep > 0 {
                isMajor = (t + offset).truncatingRemainder(dividingBy: majorStep) == 0
            } else {
                let previous = Date(timeIntervalSince1970: t - step)
                isMajor = calendar.component(.month, from: previous) != calendar.component(.month, from: date)
            }
            return TimeTick(index: index(at: t), date: date, isMajor: isMajor, label: label(for: date, step: step, calendar: calendar))
        }
        return TimeAxis(step: step, ticks: ticks)
    }

    /// Ticks at the start of every month, quarter, year and so on. January shows the year.
    private static func monthAxis(from tLo: Double, to tHi: Double, minStep: Double, timeZone: TimeZone,
                                  index: (Double) -> Double) -> TimeAxis {
        // The shortest month has 28 days, and a quarter that starts in January 90 or 91.
        let months = monthSteps.first { Double($0) * ($0 == 1 ? 28 : 30) * 86400 >= minStep } ?? monthSteps[monthSteps.count - 1]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let first = calendar.dateComponents([.year, .month], from: Date(timeIntervalSince1970: tLo))
        var month = ((first.year ?? 1970) * 12 + (first.month ?? 1) - 1) / months * months
        var ticks: [TimeTick] = []
        while ticks.count < 400, let date = calendar.date(from: DateComponents(year: month / 12, month: month % 12 + 1)),
              date.timeIntervalSince1970 <= tHi {
            let t = date.timeIntervalSince1970
            if t >= tLo {
                let isJanuary = month % 12 == 0
                ticks.append(TimeTick(index: index(t), date: date, isMajor: isJanuary,
                                      label: isJanuary ? String(month / 12) : monthNames[month % 12]))
            }
            month += months
        }
        return TimeAxis(step: Double(months) * 30.436875 * 86400, ticks: ticks)
    }

    private static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "14:30" within a day, "Dec 15" at midnight and for steps of a day or more.
    public static func label(for date: Date, step: TimeInterval, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: date)
        let month = monthNames[(c.month ?? 1) - 1]
        if step >= 86400 || (c.hour == 0 && c.minute == 0 && c.second == 0) {
            return "\(month) \(c.day ?? 1)"
        }
        let hm = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        return step < 60 ? hm + String(format: ":%02d", c.second ?? 0) : hm
    }
}

/// Everything needed to place grid lines and axis labels for one view state.
/// The renderer and `ChartView` both build it, so lines and labels agree.
public struct GridAxes: Sendable, Equatable {
    public var valueMin: Double
    public var valueMax: Double
    /// Visible index range.
    public var lo: Double
    public var hi: Double
    public var price: GridTicks.PriceAxis
    public var time: GridTicks.TimeAxis?

    /// Vertical position of a value, 0 at the bottom and 1 at the top.
    public func yFraction(_ value: Double) -> Double { (value - valueMin) / (valueMax - valueMin) }
    /// Horizontal position of a candle index, 0 at the left and 1 at the right.
    public func xFraction(_ index: Double) -> Double { (index - lo) / (hi - lo) }

    /// `size` is the view size in points.
    public static func make(candles: [ChartCandle], lineValues: [Double]?, series: ChartSeries,
                            viewport: ChartViewport, size: CGSize, timeZone: TimeZone = .current) -> GridAxes? {
        let count = Swift.max(candles.count, lineValues?.count ?? 0)
        let (lo, hi) = viewport.visibleRange(candleCount: count)
        let range: (min: Double, max: Double)?
        if let manual = viewport.manualPriceRange,
           ChartViewport.isValidPriceRange(min: manual.lowerBound, max: manual.upperBound) {
            range = (manual.lowerBound, manual.upperBound)
        } else {
            range = ChartViewport.displayRange(candles: candles, lineValues: lineValues, series: series, lo: lo, hi: hi)
        }
        guard let range else { return nil }
        return make(range: range, candles: candles, lo: lo, hi: hi, size: size, timeZone: timeZone)
    }

    static func priceTickCount(height: CGFloat) -> Int { Swift.min(Swift.max(Int(height / 64), 2), 14) }

    public static func make(range: (min: Double, max: Double), candles: [ChartCandle], lo: Double, hi: Double,
                            size: CGSize, timeZone: TimeZone = .current) -> GridAxes? {
        guard size.width > 0, size.height > 0, range.max > range.min else { return nil }
        let target = priceTickCount(height: size.height)
        return GridAxes(
            valueMin: range.min, valueMax: range.max, lo: lo, hi: hi,
            price: GridTicks.priceAxis(min: range.min, max: range.max, targetCount: target),
            time: GridTicks.timeAxis(candles: candles, lo: lo, hi: hi, widthPoints: Double(size.width),
                                     // Narrow charts have room for more than two labels only if they stand closer.
                                     minSpacing: Swift.min(Swift.max(Double(size.width) / 5, 64), 90), timeZone: timeZone))
    }
}

extension ChartViewport {
    /// The value range the chart shows for `series`: candles, line values, or both.
    public static func displayRange(candles: [ChartCandle], lineValues: [Double]?, series: ChartSeries,
                                    lo: Double, hi: Double) -> (min: Double, max: Double)? {
        let first = Swift.max(0, Int(lo.rounded(.down)))
        let last = Int(hi.rounded(.up))
        var low = Double.infinity, high = -Double.infinity
        if series.contains(.candles), first < Swift.min(candles.count, last) {
            for c in candles[first..<Swift.min(candles.count, last)] { low = Swift.min(low, c.low); high = Swift.max(high, c.high) }
        }
        // Matches the renderer: the line counts once it has two points; nil values use the closes (no copy).
        if series.contains(.line), (lineValues?.count ?? candles.count) >= 2 {
            let n = lineValues?.count ?? candles.count
            if first < Swift.min(n, last) {
                for i in first..<Swift.min(n, last) {
                    let v = lineValues?[i] ?? candles[i].close
                    if v.isFinite { low = Swift.min(low, v); high = Swift.max(high, v) }
                }
            }
        }
        return padded(low: low, high: high)
    }
}
