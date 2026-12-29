import Foundation
import Observation
import SwiftUI

/// Plays a candle history back like a video: play, pause, change speed, step and scrub.
///
/// Give it the whole history and show it with `ChartView(playback:viewport:)`. The newest candle forms as time passes:
/// along finer data if you have it, otherwise along a generated path that ends exactly on the real candle. The same
/// playhead always shows the same picture.
///
/// The playhead moves through market time, but skips the time the history has no candles for (a weekend, an outage):
/// every candle takes one `interval` of playback, and the next one follows at once.
///
/// Playback runs on the display's clock. While the display or the app sleeps it waits, and it goes on from the same
/// place. Without a display, move it yourself with `advance(by:)`, for example to render a video offscreen.
@MainActor
@Observable
public final class ChartPlayback {
    /// One trade, for `Detail.trades`.
    public struct Trade: Sendable, Equatable {
        public var time: Date
        public var price: Double
        public var size: Double

        public init(time: Date, price: Double, size: Double) {
            self.time = time
            self.price = price
            self.size = size
        }
    }

    /// Finer data, so candles form the way they really did. It may cover only a part of the history.
    public enum Detail: Sendable {
        /// Candles of a shorter interval.
        case candles([ChartCandle])
        case trades([Trade])
    }

    /// Slowest and fastest `speed`.
    public static let speedRange: ClosedRange<Double> = 0.001...1e9
    /// A longer pause between two frames means that nobody was watching: the display slept, or the app was suspended.
    static let longestFrame = 0.25
    /// Moves smaller than this part of a candle can't be seen, so they wait for the next frame.
    private static let smallestMove = 1.0 / 2_000

    // MARK: What to show

    /// The candles up to the playhead, for `ChartView(candleBuffer:version:)`. Only read it: playback owns the contents,
    /// and replaces anything written from outside the next time the playhead moves.
    public let candleBuffer = ChartCandleBuffer(maxCandles: .max)
    /// The current version of `candleBuffer`.
    public private(set) var version: UInt64 = 0
    /// The whole history, sorted by time, without unusable candles.
    public private(set) var history: [ChartCandle] = []
    /// Seconds of market time per candle.
    public private(set) var interval: TimeInterval = 60

    // MARK: State

    /// The playhead in candles: 12.5 means that 12 candles are complete and the next one is halfway.
    public private(set) var position = 0.0
    public private(set) var isPlaying = false
    /// Starts over at `leadIn` instead of stopping at the end.
    public var loops = false
    /// Number of candles that are already there when playback starts, restarts or loops.
    public var leadIn: Int
    /// Seconds of market time per second. Changing it never moves the playhead.
    ///
    /// `load` keeps what you set last: a `speed` stays the same speed, and `candlesPerSecond` the same number of
    /// candles. If you set neither, every history plays 4 candles per second.
    public var speed: Double {
        get {
            let speed = switch rate {
            case .speed(let speed): speed
            case .pace(let candlesPerSecond): candlesPerSecond * interval
            }
            return min(max(speed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        }
        set { if newValue.isFinite { rate = .speed(newValue) } }
    }
    /// `speed` as candles per second.
    public var candlesPerSecond: Double {
        get { speed / interval }
        set { if newValue.isFinite { rate = .pace(newValue) } }
    }
    /// The market time at the playhead, or nil without a history. Filter other time series by it to let them follow
    /// (see `past(_:by:)`).
    public var currentTime: Date? { time(at: position) }
    /// The playhead as a fraction of the history, 0 to 1.
    public var progress: Double { history.isEmpty ? 0 : position / Double(history.count) }
    public var isAtEnd: Bool { !history.isEmpty && position >= Double(history.count) }

    /// `position` for text and scrubbers: while playing it changes 30 times a second instead of every frame.
    private(set) var displayedPosition = 0.0

    private enum Rate { case speed(Double), pace(Double) }
    private var rate = Rate.pace(4)
    @ObservationIgnored private var exactPosition = 0.0
    @ObservationIgnored private var sinceDisplayed = 0.0
    /// Number of candles in the buffer that equal the history.
    @ObservationIgnored private var completeCount = 0
    @ObservationIgnored private var parts: [ChartCandle] = []
    @ObservationIgnored private var partDuration: TimeInterval = 0
    @ObservationIgnored private var formation: (index: Int, value: CandleFormation)?
    @ObservationIgnored private let seed: UInt64
    @ObservationIgnored private let clock: any PlaybackClock
    @ObservationIgnored private var lastFrame: TimeInterval?
    @ObservationIgnored private var playsAfterScrubbing: Bool?

    /// - Parameters:
    ///   - candles: the history to play.
    ///   - interval: seconds per candle. `nil` takes the usual distance between the candles.
    ///   - detail: finer data for the forming candle.
    ///   - speed: seconds of market time per second. `nil` plays 4 candles per second.
    ///   - leadIn: number of candles that are already there at the start.
    ///   - seed: another seed gives other paths inside the candles.
    public convenience init(candles: [ChartCandle] = [], interval: TimeInterval? = nil, detail: Detail? = nil,
                            speed: Double? = nil, leadIn: Int = 0, seed: UInt64 = 0) {
        self.init(candles: candles, interval: interval, detail: detail, speed: speed, leadIn: leadIn, seed: seed,
                  clock: DisplayPlaybackClock())
    }

    init(candles: [ChartCandle], interval: TimeInterval? = nil, detail: Detail? = nil, speed: Double? = nil, leadIn: Int = 0,
         seed: UInt64 = 0, clock: any PlaybackClock) {
        self.leadIn = leadIn
        self.seed = seed
        self.clock = clock
        load(candles, interval: interval, detail: detail)
        if let speed { self.speed = speed }
        clock.onFrame = { [weak self] time in self?.frame(at: time) ?? false }
    }

    /// Replaces the history and pauses at its start. See `speed` for what happens to it.
    /// - Parameter interval: seconds per candle. `nil` takes the usual distance between the candles, or keeps the last
    ///   interval when there are fewer than two.
    public func load(_ candles: [ChartCandle], interval: TimeInterval? = nil, detail: Detail? = nil) {
        pause()
        history = Self.usable(candles)
        if let interval, interval.isFinite, interval > 0 {
            self.interval = interval
        } else if let gap = Self.usualGap(history) {
            self.interval = gap
        }
        switch detail {
        case .candles(let finer):
            parts = Self.usable(finer)
            partDuration = Self.usualGap(parts) ?? self.interval
        case .trades(let trades):
            parts = Self.sorted(trades.lazy.filter { $0.price.isFinite && $0.time.timeIntervalSince1970.isFinite }.map {
                ChartCandle(time: $0.time, open: $0.price, high: $0.price, low: $0.price, close: $0.price, volume: $0.size)
            })
            partDuration = 0
        case nil:
            parts = []
        }
        formation = nil
        completeCount = 0
        move(to: startPosition, jumps: true)
    }

    // MARK: Transport

    /// Plays from the playhead, or from the start when it is at the end.
    public func play() {
        guard !isPlaying, !history.isEmpty else { return }
        if isAtEnd { move(to: startPosition, jumps: true) }
        isPlaying = true
        lastFrame = nil
        clock.start()
    }

    public func pause() {
        guard isPlaying else { return }
        isPlaying = false
        clock.stop()
        exactPosition = position
        displayedPosition = position
    }

    public func togglePlaying() {
        if isPlaying { pause() } else { play() }
    }

    /// Moves the playhead to a market time. A time without a candle moves it to the next candle's open.
    public func seek(to time: Date) {
        guard time.timeIntervalSince1970.isFinite else { return }
        move(to: position(at: time), jumps: true)
    }

    /// Moves the playhead to a fraction of the history, 0 to 1.
    public func seek(toProgress progress: Double) {
        guard progress.isFinite else { return }
        move(to: progress * Double(history.count), jumps: true)
    }

    /// Pauses, and moves the playhead by whole candles. From inside a candle, the first step forward completes it and
    /// the first step back undoes it.
    public func step(by candles: Int) {
        pause()
        // A playhead that rounding left a hair off a boundary is on it.
        let nearest = position.rounded()
        let from = abs(position - nearest) < 1e-6 ? nearest : (candles > 0 ? position.rounded(.down) : position.rounded(.up))
        move(to: from + Double(candles), jumps: true)
    }

    /// Call when a scrubber's drag begins: playback waits until `endScrubbing()`.
    public func beginScrubbing() {
        guard playsAfterScrubbing == nil else { return }
        playsAfterScrubbing = isPlaying
        pause()
    }

    public func endScrubbing() {
        // Dropped at the end, the playhead stays there instead of starting over.
        if playsAfterScrubbing == true, !isAtEnd { play() }
        playsAfterScrubbing = nil
    }

    /// Moves the playhead by `seconds` of real time at the current speed, whether playing or not.
    public func advance(by seconds: Double) {
        guard !history.isEmpty, seconds.isFinite, seconds > 0 else { return }
        let end = Double(history.count), start = startPosition
        exactPosition += seconds * candlesPerSecond
        sinceDisplayed += seconds
        if exactPosition >= end {
            guard loops else {
                move(to: end, jumps: false)
                pause()
                return
            }
            move(to: start + (exactPosition - end).truncatingRemainder(dividingBy: end - start), jumps: true)
        } else if exactPosition - position >= Self.smallestMove {
            move(to: exactPosition, jumps: false)
        }
    }

    // MARK: Speed

    /// Speeds worth offering for this interval: real time, a quarter of it, and from 1 candle in 4 seconds to 1,000 per second.
    public var speedPresets: [Double] {
        let paced = [0.25, 0.5, 1, 2, 5, 10, 25, 50, 100, 250, 1_000].map { $0 * interval }
        return Set([0.25, 1] + paced).filter { Self.speedRange.contains($0) }.sorted()
    }

    /// Goes `steps` presets faster, or slower when negative.
    public func changeSpeed(by steps: Int) {
        let presets = speedPresets, now = speed
        guard steps != 0, let last = presets.indices.last else { return }
        // Between two presets, the first step goes to the neighbor.
        let index = steps > 0 ? (presets.lastIndex { $0 <= now * (1 + 1e-9) } ?? -1) + min(steps, last + 1)
                              : (presets.firstIndex { $0 >= now * (1 - 1e-9) } ?? last + 1) + max(steps, -last - 1)
        speed = presets[min(max(index, 0), last)]
    }

    // MARK: Other data that follows the playhead

    /// The part of a time series that has happened at the playhead. `items` must be sorted by time. Copies nothing.
    ///
    ///     let trades = playback.past(allTrades) { $0.time }
    public func past<Items: RandomAccessCollection>(_ items: Items, by time: (Items.Element) -> Date) -> Items.SubSequence {
        guard let now = currentTime else { return items.prefix(0) }
        return items[..<Self.firstIndex(in: items) { time($0) > now }]
    }

    /// A viewport binding for `ChartView` that glides with the forming candle while it follows the latest one,
    /// instead of moving on by a whole candle at a time. A viewport the user has panned away stays where it is, unless a
    /// seek or a loop leaves it without any candle: then the chart follows the playhead again. A price scale the user has
    /// locked stays locked, so prices far from it are out of view until it is reset (`manualPriceRange`).
    public func gliding(_ viewport: Binding<ChartViewport>) -> Binding<ChartViewport> {
        let count = history.isEmpty ? 0 : max(position.rounded(.up), 1), offset = position - count
        return Binding {
            var shown = viewport.wrappedValue
            if shown.isEmpty(candleCount: Int(count)) {
                shown.rightEdge = nil
                shown.lostItsCandles = true
            }
            shown.followOffset = offset
            return shown
        } set: { new in
            var stored = new
            stored.followOffset = 0
            stored.lostItsCandles = false
            viewport.wrappedValue = stored
        }
    }

    // MARK: Playhead

    private var startPosition: Double { Double(min(max(leadIn, 0), max(history.count - 1, 0))) }

    /// Returns false when the clock may stop.
    private func frame(at time: TimeInterval) -> Bool {
        guard isPlaying else { return false }
        if let lastFrame { advance(by: min(time - lastFrame, Self.longestFrame)) }
        lastFrame = time
        return isPlaying
    }

    /// Shows the history as it was at `target`. Only the candles between the old and the new playhead are touched.
    /// `jumps` tells the renderer to show the new place at once instead of easing to it.
    private func move(to target: Double, jumps: Bool) {
        let count = history.count
        let target = min(max(target, 0), Double(count))
        let complete = Int(target)
        let forming: ChartCandle? = if complete < count, target > Double(complete) || complete == 0 {
            formation(at: complete).candle(at: target - Double(complete))
        } else {
            nil // exactly between two candles: the next one hasn't opened yet
        }
        if candleBuffer.version != version { completeCount = 0 } // someone else wrote to the buffer
        let from = min(completeCount, complete)
        let new = candleBuffer.applyPlayback(from: from, complete: history[from..<complete], forming: forming, jumps: jumps,
                                             candlesPerSecond: candlesPerSecond, time: time(at: target), interval: interval)
        completeCount = complete
        exactPosition = target
        if position != target { position = target }
        if version != new { version = new }
        if jumps || !isPlaying || sinceDisplayed >= 1 / 30.5 {
            sinceDisplayed = 0
            if displayedPosition != target { displayedPosition = target }
        }
    }

    private func formation(at index: Int) -> CandleFormation {
        if let formation, formation.index == index { return formation.value }
        let candle = history[index], duration = duration(of: index)
        let first = Self.firstIndex(in: parts) { $0.time >= candle.time }
        let end = Self.firstIndex(in: parts[first...]) { $0.time.timeIntervalSince(candle.time) >= duration }
        let value = CandleFormation(candle: candle, parts: parts[first..<end], partDuration: partDuration, duration: duration, seed: seed)
            ?? CandleFormation(candle: candle, seed: seed)
        formation = (index, value)
        return value
    }

    /// The interval, or less when the next candle opens earlier.
    private func duration(of index: Int) -> TimeInterval {
        guard index + 1 < history.count else { return interval }
        return min(interval, history[index + 1].time.timeIntervalSince(history[index].time))
    }

    /// The market time at a playhead.
    func time(at position: Double) -> Date? {
        guard let last = history.last else { return nil }
        let index = Int(min(max(position, 0), Double(history.count)))
        guard index < history.count else { return last.time.addingTimeInterval(interval) }
        return history[index].time.addingTimeInterval((position - Double(index)) * duration(of: index))
    }

    private func position(at time: Date) -> Double {
        let next = Self.firstIndex(in: history) { $0.time > time }
        guard next > 0 else { return 0 }
        let index = next - 1
        return Double(index) + min(time.timeIntervalSince(history[index].time) / duration(of: index), 1)
    }

    // MARK: Cleaning up input

    /// Sorted by time, one candle per time (the last one given), and only finite prices and times.
    static func usable(_ candles: [ChartCandle]) -> [ChartCandle] {
        func isFinite(_ c: ChartCandle) -> Bool {
            c.open.isFinite && c.high.isFinite && c.low.isFinite && c.close.isFinite && c.time.timeIntervalSince1970.isFinite
        }
        // The usual case shares the caller's storage.
        if candles.allSatisfy(isFinite), zip(candles, candles.dropFirst()).allSatisfy({ $0.time < $1.time }) { return candles }
        var result: [ChartCandle] = []
        for candle in sorted(candles.filter(isFinite)) {
            if result.last?.time == candle.time { result[result.count - 1] = candle } else { result.append(candle) }
        }
        return result
    }

    private static func sorted(_ candles: some Sequence<ChartCandle>) -> [ChartCandle] {
        candles.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    /// The median distance between neighbors, which gaps don't change. Nil below two candles.
    static func usualGap(_ candles: [ChartCandle]) -> TimeInterval? {
        guard candles.count > 1 else { return nil }
        let gaps = zip(candles, candles.dropFirst()).map { $1.time.timeIntervalSince($0.time) }.sorted()
        return gaps[(gaps.count - 1) / 2]
    }

    /// The first index whose element meets a condition that holds from some point on.
    private static func firstIndex<C: RandomAccessCollection>(in items: C, where condition: (C.Element) -> Bool) -> C.Index {
        var low = items.startIndex, count = items.count
        while count > 0 {
            let half = count / 2
            let middle = items.index(low, offsetBy: half)
            if condition(items[middle]) {
                count = half
            } else {
                low = items.index(after: middle)
                count -= half + 1
            }
        }
        return low
    }
}

extension ChartView {
    /// Creates a chart that shows a playback, gliding along with it. The chart changes on every frame while playing,
    /// so give it a small view of its own: only that view's body runs again.
    public init(playback: ChartPlayback, viewport: Binding<ChartViewport>, series: ChartSeries = .candles,
                effects: ChartEffects = .standard, style: ChartStyle = ChartStyle(), title: String? = nil,
                priceLines: [ChartPriceLine] = [], onCrosshairChange: ((ChartCrosshairPoint?) -> Void)? = nil) {
        self.init(candleBuffer: playback.candleBuffer, version: playback.version, viewport: playback.gliding(viewport),
                  series: series, effects: effects, style: style, title: title, priceLines: priceLines,
                  onCrosshairChange: onCrosshairChange)
    }
}
