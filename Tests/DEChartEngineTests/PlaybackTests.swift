import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import DEChartEngine

/// A display clock the test moves by hand.
@MainActor
final class ManualClock: PlaybackClock {
    var onFrame: ((TimeInterval) -> Bool)?
    private(set) var isRunning = false
    private var now = 100.0
    func start() { isRunning = true }
    func stop() { isRunning = false }
    /// Lets `seconds` pass in frames of `frame` seconds.
    func run(_ seconds: Double, frame: Double = 1.0 / 60) {
        for _ in 0..<Int((seconds / frame).rounded()) { tick(after: frame) }
    }
    func tick(after seconds: Double) {
        now += seconds
        if isRunning, onFrame?(now) != true { isRunning = false }
    }
}

enum PlaybackSamples {
    static let start = Date(timeIntervalSince1970: 1_700_000_000)

    /// A trending random walk with wicks and uneven volume.
    static func candles(_ count: Int, interval: Double = 60, seed: UInt64 = 3) -> [ChartCandle] {
        var rng = SeededGenerator(seed: seed)
        var price = 50_000.0, drift = 0.0, vol = 1.0
        return (0..<count).map { i in
            if i % 40 == 0 { drift = Double.random(in: -9...10, using: &rng); vol = Double.random(in: 0.5...1.8, using: &rng) }
            let open = price
            price += drift * vol + Double.random(in: -45...45, using: &rng) * vol
            let high = max(open, price) + Double.random(in: 0...28, using: &rng) * vol
            let low = min(open, price) - Double.random(in: 0...28, using: &rng) * vol
            return ChartCandle(time: start.addingTimeInterval(Double(i) * interval), open: open, high: high, low: low, close: price,
                               volume: abs(price - open) * 0.4 + Double.random(in: 2...14, using: &rng) * vol)
        }
    }
}

@Suite struct CandleFormationTests {
    private let candle = ChartCandle(time: PlaybackSamples.start, open: 100, high: 106, low: 97, close: 103, volume: 12)

    @Test func pathTouchesBothExtremesAndStaysInside() {
        for seed in 0..<200 as Range<UInt64> {
            for steps in [3, 40, 240] {
                let path = candle.intraCandlePath(steps: steps, seed: seed)
                #expect(path.count == steps + 1 && path.first == 100 && path.last == 103)
                #expect(path.max() == 106 && path.min() == 97)
            }
        }
        #expect(candle.intraCandlePath(steps: 240, seed: 1) == candle.intraCandlePath(steps: 240, seed: 1))
        #expect(candle.intraCandlePath(steps: 240, seed: 1) != candle.intraCandlePath(steps: 240, seed: 2))
    }

    @Test func aStrongCandleTakesTheShortWay() {
        let strong = ChartCandle(time: PlaybackSamples.start, open: 100, high: 110.2, low: 99.8, close: 110)
        let lowFirst = (0..<200 as Range<UInt64>).filter { seed in
            let path = strong.intraCandlePath(steps: 60, seed: seed)
            return path.firstIndex(of: 99.8)! < path.firstIndex(of: 110.2)!
        }
        #expect(lowFirst.count > 180)
    }

    @Test func candleGrowsIntoTheRealOne() {
        for seed in 0..<50 as Range<UInt64> {
            let formation = CandleFormation(candle: candle, seed: seed)
            var last = formation.candle(at: 0)
            #expect(last.close == 100 && last.high == 100 && last.low == 100 && last.volume == 0)
            for i in 1...1_000 {
                let c = formation.candle(at: Double(i) / 1_000)
                #expect(c.open == 100 && c.time == candle.time)
                #expect(c.high >= last.high && c.low <= last.low && c.volume >= last.volume)
                #expect(c.high <= 106 && c.low >= 97 && c.close <= c.high && c.close >= c.low)
                last = c
            }
            #expect(last == candle)
            // No last-moment jump either.
            let end = formation.candle(at: 1 - 1e-9)
            #expect(abs(end.close - 103) < 1e-5 && end.high == 106 && end.low == 97 && abs(end.volume - 12) < 1e-6)
        }
    }

    @Test func oddCandlesDoNotCrash() {
        var flat = candle
        (flat.high, flat.low, flat.close) = (100, 100, 100)
        #expect(CandleFormation(candle: flat, seed: 1).candle(at: 0.5).close == 100)
        // High below the body, a range that overflows, no volume.
        for odd in [ChartCandle(time: candle.time, open: 5, high: 4, low: 6, close: 7, volume: .nan),
                    ChartCandle(time: candle.time, open: -1e308, high: 1.7e308, low: -1.7e308, close: 1e308, volume: -3)] {
            for i in 0...20 {
                let c = CandleFormation(candle: odd, seed: 1).candle(at: Double(i) / 21)
                #expect(c.close.isFinite && c.high >= c.close && c.low <= c.close && c.volume == 0)
            }
        }
        #expect(candle.intraCandlePath(steps: -5, seed: 0).count == 2)
    }
}

@MainActor
@Suite struct ChartPlaybackTests {
    private let clock = ManualClock()

    private func make(_ candles: [ChartCandle], detail: ChartPlayback.Detail? = nil, speed: Double? = 60, leadIn: Int = 0) -> ChartPlayback {
        ChartPlayback(candles: candles, detail: detail, speed: speed, leadIn: leadIn, clock: clock)
    }

    /// What the chart shows must be the history up to the playhead, plus the candle that is forming.
    private func expectConsistent(_ playback: ChartPlayback, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        let shown = playback.candleBuffer.snapshot(), complete = Int(playback.position)
        #expect(Array(shown.prefix(complete)) == Array(playback.history.prefix(complete)), comment, sourceLocation: sourceLocation)
        let forms = playback.position > Double(complete) || complete == 0
        #expect(shown.count == complete + (forms ? 1 : 0), comment, sourceLocation: sourceLocation)
        #expect(playback.version == playback.candleBuffer.version, comment, sourceLocation: sourceLocation)
    }

    @Test func showsOnlyThePast() {
        let candles = PlaybackSamples.candles(50)
        let playback = make(candles)
        #expect(playback.candleBuffer.snapshot().map(\.close) == [candles[0].open])
        playback.seek(toProgress: 0.25)
        #expect(playback.position == 12.5)
        #expect(playback.currentTime == candles[12].time.addingTimeInterval(30))
        expectConsistent(playback)
        playback.seek(toProgress: 1)
        #expect(playback.candleBuffer.snapshot() == candles)
        #expect(playback.isAtEnd && playback.progress == 1)
        #expect(playback.currentTime == candles[49].time.addingTimeInterval(60))
    }

    @Test func sameSpeedAtEveryFrameRate() {
        let candles = PlaybackSamples.candles(100)
        var ends: [[ChartCandle]] = []
        for fps in [24.0, 60, 120, 240] {
            let playback = make(candles, speed: 90)     // 1.5 candles per second
            playback.play()
            clock.tick(after: 5)                        // the first frame only starts the clock
            #expect(playback.position == 0)
            clock.run(10, frame: 1 / fps)
            #expect(abs(playback.position - 15) < 0.001)
            playback.pause()
            playback.seek(to: candles[0].time.addingTimeInterval(900))
            ends.append(playback.candleBuffer.snapshot())
        }
        #expect(ends.allSatisfy { $0 == ends[0] })
    }

    @Test func speedChangesNeverMoveThePlayhead() {
        let playback = make(PlaybackSamples.candles(100))
        playback.play()
        clock.tick(after: 1)
        clock.run(2.5)
        let before = playback.position, shown = playback.candleBuffer.snapshot()
        #expect(abs(before - 2.5) < 0.001)
        playback.speed = 600
        #expect(playback.position == before && playback.candleBuffer.snapshot() == shown)
        clock.run(1)
        #expect(abs(playback.position - 12.5) < 0.001)
        #expect(playback.candlesPerSecond == 10)
        playback.candlesPerSecond = 0.5
        #expect(playback.speed == 30)
        for bad in [Double.nan, .infinity, -.infinity] { playback.speed = bad; #expect(playback.speed == 30) }
        playback.speed = -4
        #expect(playback.speed == ChartPlayback.speedRange.lowerBound)
    }

    @Test func sleepAndPauseDoNotCount() {
        let playback = make(PlaybackSamples.candles(1_000))
        playback.play()
        clock.tick(after: 1)
        clock.run(1)
        clock.tick(after: 3_600)                        // the display slept for an hour
        #expect(playback.position < 1.3)
        playback.pause()
        let paused = playback.position
        #expect(!clock.isRunning)
        clock.run(5)
        playback.play()
        clock.tick(after: 0.1)
        #expect(playback.position == paused)            // the pause doesn't count, nor the time to the first frame
        clock.run(1)
        #expect(abs(playback.position - paused - 1) < 0.001)
        // A slow frame does count.
        let slow = playback.position
        clock.tick(after: 0.2)
        #expect(abs(playback.position - slow - 0.2) < 0.001)
    }

    @Test func fastPlaybackSkipsNoCandle() {
        let candles = PlaybackSamples.candles(5_000)
        let playback = make(candles, speed: 60 * 3_000) // 50 candles per frame
        playback.play()
        clock.tick(after: 1)
        for _ in 0..<60 {
            clock.tick(after: 1.0 / 60)
            expectConsistent(playback)
        }
        #expect(abs(playback.position - 3_000) < 0.01)
        clock.run(1)
        #expect(playback.isAtEnd && !playback.isPlaying && !clock.isRunning)
        #expect(playback.candleBuffer.snapshot() == candles)
    }

    @Test func slowPlaybackUpdatesOnlyWhatCanBeSeen() {
        let playback = make(PlaybackSamples.candles(10), speed: 0.25)
        playback.play()
        clock.tick(after: 1)
        let before = playback.version
        clock.run(60, frame: 1.0 / 120)                 // a quarter of a candle in 7,200 frames
        #expect(abs(playback.position - 0.25) < 0.001)
        #expect(playback.version - before <= 500)
    }

    @Test func playAtTheEndStartsOver() {
        let playback = make(PlaybackSamples.candles(10), leadIn: 4)
        #expect(playback.position == 4)
        playback.seek(toProgress: 1)
        playback.play()
        #expect(playback.position == 4 && playback.isPlaying)
        // A lead-in longer than the history still leaves something to play.
        #expect(make(PlaybackSamples.candles(3), leadIn: 99).position == 2)
        #expect(make(PlaybackSamples.candles(3), leadIn: -9).position == 0)
    }

    @Test func loopingWrapsToTheLeadInAndKeepsTime() {
        let playback = make(PlaybackSamples.candles(10), leadIn: 4)
        playback.loops = true
        playback.play()
        clock.tick(after: 1)
        clock.run(7.5)                                  // 6 candles to the end, then 1.5 more
        #expect(playback.isPlaying && abs(playback.position - 5.5) < 0.001)
        expectConsistent(playback)
        playback.speed = 1e9                            // many loops within one frame
        clock.run(0.1)
        #expect(playback.position >= 4 && playback.position < 10)
    }

    @Test func gapsAreSkipped() {
        // Friday's last candle, a weekend, and a missing candle.
        var candles = PlaybackSamples.candles(20)
        for i in 10..<20 { candles[i].time += 2 * 86_400 }
        candles.remove(at: 15)
        let playback = make(candles)
        #expect(playback.interval == 60)
        playback.play()
        clock.tick(after: 1)
        clock.run(9.99, frame: 0.01)
        #expect(playback.currentTime! < candles[9].time.addingTimeInterval(60))
        clock.run(0.02, frame: 0.01)
        #expect(playback.currentTime! >= candles[10].time)
        #expect(playback.currentTime! < candles[10].time.addingTimeInterval(1))
        clock.run(5.5)
        #expect(abs(playback.position - 15.5) < 0.02)
        // Any time within the gap is the open after it.
        playback.seek(to: candles[9].time.addingTimeInterval(86_400))
        #expect(playback.position == 10 && playback.currentTime == candles[10].time)
    }

    @Test func seekByDate() {
        let candles = PlaybackSamples.candles(100)
        let playback = make(candles)
        for (offset, position) in [(-500.0, 0.0), (0, 0), (90, 1.5), (60 * 99, 99), (1e9, 100)] {
            playback.seek(to: candles[0].time.addingTimeInterval(offset))
            #expect(playback.position == position)
            expectConsistent(playback)
        }
        playback.seek(toProgress: 0.5)
        playback.seek(to: Date(timeIntervalSince1970: .nan))
        playback.seek(toProgress: .nan)
        #expect(playback.position == 50)
        playback.seek(toProgress: -3)
        #expect(playback.position == 0)
    }

    @Test func scrubbingShowsTheSamePictureFromEverywhere() {
        let candles = PlaybackSamples.candles(300)
        let a = make(candles), b = make(candles)
        var rng = SeededGenerator(seed: 1)
        for _ in 0..<300 {
            let progress = Double.random(in: 0...1, using: &rng)
            a.seek(toProgress: progress)
            expectConsistent(a)
            b.seek(toProgress: Double.random(in: 0...1, using: &rng))
            b.seek(toProgress: progress)
            #expect(a.candleBuffer.snapshot() == b.candleBuffer.snapshot())
        }
        // Playing there gives the same candle, too.
        b.seek(toProgress: 0)
        b.advance(by: 100.25)
        a.seek(toProgress: 100.25 / 300)
        #expect(abs(a.candleBuffer.last!.close - b.candleBuffer.last!.close) < 1e-6)
    }

    @Test func steppingLandsOnWholeCandles() {
        let candles = PlaybackSamples.candles(10)
        let playback = make(candles)
        playback.play()
        clock.tick(after: 1)
        clock.run(3.4)
        playback.step(by: 1)
        #expect(playback.position == 4 && !playback.isPlaying)
        #expect(playback.candleBuffer.snapshot() == Array(candles.prefix(4)))
        playback.step(by: -1)
        #expect(playback.position == 3)
        playback.seek(toProgress: 0.34)
        playback.step(by: -1)
        #expect(playback.position == 3)
        playback.seek(toProgress: 0.3 + 1e-9)           // a hair past the boundary counts as on it
        playback.step(by: -1)
        #expect(playback.position == 2)
        playback.step(by: -50)
        #expect(playback.position == 0)
        playback.step(by: 50)
        #expect(playback.isAtEnd)
    }

    @Test func scrubbingHoldsPlaybackAndResumes() {
        let playback = make(PlaybackSamples.candles(100))
        playback.play()
        playback.beginScrubbing()
        playback.beginScrubbing()                       // called on every drag event
        #expect(!playback.isPlaying)
        playback.seek(toProgress: 0.5)
        playback.endScrubbing()
        #expect(playback.isPlaying && playback.position == 50)
        playback.beginScrubbing()
        playback.seek(toProgress: 1)
        playback.endScrubbing()
        #expect(!playback.isPlaying && playback.isAtEnd)
        playback.endScrubbing()
        playback.seek(toProgress: 0.1)
        playback.beginScrubbing()
        playback.endScrubbing()
        #expect(!playback.isPlaying)                    // was paused before
    }

    @Test func badHistoryIsCleanedUp() {
        #expect(make([]).candleBuffer.isEmpty)
        let empty = make([])
        empty.play(); empty.step(by: 1); empty.seek(toProgress: 0.5); empty.seek(to: .now); empty.advance(by: 1)
        #expect(!empty.isPlaying && empty.currentTime == nil && empty.progress == 0 && !empty.isAtEnd)

        let good = PlaybackSamples.candles(6)
        var bad = good
        bad[2].close = .nan
        bad[3].time = Date(timeIntervalSince1970: .infinity)
        var newer = good[1]
        newer.close += 1
        let playback = make([bad[5], bad[1], bad[0], bad[2], bad[3], bad[4], newer])
        #expect(playback.history == [good[0], newer, good[4], good[5]])
        let single = make([good[0]])
        single.advance(by: 0.5)
        #expect(single.position == 0.5 && single.interval == 60)
    }

    @Test func trackedDetailShapesTheCandle() {
        let hours = PlaybackSamples.candles(3, interval: 3_600)
        let t = hours[1].time, h = hours[1]
        // The middle hour jumps to its high after 15 minutes and falls to its low after 45.
        let trades = [(0.0, h.open, 1.0), (900, h.high, 2), (2_700, h.low, 1), (3_599, h.close, 4)].map {
            ChartPlayback.Trade(time: t.addingTimeInterval($0.0), price: $0.1, size: $0.2)
        }
        let playback = make(hours, detail: .trades(trades.reversed()))
        func shown(_ seconds: Double) -> ChartCandle {
            playback.seek(to: t.addingTimeInterval(seconds))
            return playback.candleBuffer.last!
        }
        #expect(shown(899).high == h.open && shown(899).close == h.open)
        #expect(shown(901).high == h.high && shown(901).close == h.high && shown(901).low == h.open)
        #expect(abs(shown(901).volume - h.volume * 3 / 8) < 1e-9)
        #expect(shown(2_701).low == h.low && shown(2_701).close == h.low)
        #expect(shown(3_600) == h)
        // A trade far outside of the candle's range doesn't stretch it.
        let outlier = make(hours, detail: .trades([.init(time: t, price: h.high * 3, size: 1), .init(time: t + 1_800, price: 0, size: 1)]))
        outlier.seek(to: t.addingTimeInterval(1_900))
        #expect(outlier.candleBuffer.last!.high == h.high && outlier.candleBuffer.last!.low == h.low)
        // Hours without detail still form.
        playback.seek(to: hours[0].time.addingTimeInterval(1_800))
        #expect(playback.candleBuffer.last!.high > playback.candleBuffer.last!.low)
    }

    @Test func finerCandlesShapeTheCandle() {
        let minutes = PlaybackSamples.candles(600)
        let hours = stride(from: 0, to: 600, by: 60).map { i -> ChartCandle in
            let part = minutes[i..<(i + 60)]
            return ChartCandle(time: part.first!.time, open: part.first!.open, high: part.map(\.high).max()!, low: part.map(\.low).min()!,
                               close: part.last!.close, volume: part.map(\.volume).reduce(0, +))
        }
        let playback = make(hours, detail: .candles(minutes))
        for minute in [1, 7, 59, 61, 333] {
            playback.seek(to: minutes[minute].time)
            let first = minute / 60 * 60, past = minutes[first..<minute], shown = playback.candleBuffer.last!
            #expect(abs(shown.close - past.last!.close) < 1e-6)
            #expect(abs(shown.high - past.map(\.high).max()!) < 1e-6 && abs(shown.low - past.map(\.low).min()!) < 1e-6)
            #expect(abs(shown.volume - past.map(\.volume).reduce(0, +)) < 1e-6)
        }
    }

    @Test func otherDataFollowsThePlayhead() {
        let playback = make(PlaybackSamples.candles(100))
        let events = (0..<200).map { PlaybackSamples.start.addingTimeInterval(Double($0) * 30) }
        playback.seek(toProgress: 0.1)
        #expect(playback.past(events) { $0 }.count == 21)   // 0 s to 600 s
        playback.seek(toProgress: 0)
        #expect(playback.past(events) { $0 }.count == 1)
        #expect(make([]).past(events) { $0 }.isEmpty)
    }

    @Test func speedPresetsAndSteps() {
        let playback = make(PlaybackSamples.candles(10))
        #expect(playback.speedPresets.prefix(5) == [0.25, 1, 15, 30, 60])
        #expect(playback.speedPresets.last == 60_000)
        playback.changeSpeed(by: 1)
        #expect(playback.speed == 120)
        playback.speed = 100
        playback.changeSpeed(by: -1)
        #expect(playback.speed == 60)
        playback.speed = 100
        playback.changeSpeed(by: 1)
        #expect(playback.speed == 120)
        playback.changeSpeed(by: -.max)
        #expect(playback.speed == 0.25)
        playback.changeSpeed(by: .max)
        #expect(playback.speed == 60_000)
        #expect(ChartPlayback(candles: PlaybackSamples.candles(10, interval: 86_400), clock: clock).candlesPerSecond == 4)
    }

    @Test func loadingKeepsThePace() {
        let days = PlaybackSamples.candles(10, interval: 86_400), hours = PlaybackSamples.candles(10, interval: 3_600)
        // Never set: the default pace at every interval, also after starting out empty.
        let playback = ChartPlayback(candles: [], clock: clock)
        #expect(playback.candlesPerSecond == 4)
        playback.load(days)
        #expect(playback.candlesPerSecond == 4 && playback.speed == 4 * 86_400)
        // An empty history says nothing about the interval.
        playback.load([])
        #expect(playback.interval == 86_400 && playback.candlesPerSecond == 4)
        playback.load(hours)
        #expect(playback.interval == 3_600 && playback.candlesPerSecond == 4)
        // Set as a pace, it stays a pace; set as a market speed, it stays that speed.
        playback.candlesPerSecond = 10
        playback.load(days)
        #expect(playback.candlesPerSecond == 10)
        playback.speed = 3_600
        playback.load(hours)
        #expect(playback.speed == 3_600 && playback.candlesPerSecond == 1)
        playback.candlesPerSecond = Double.nan
        #expect(playback.speed == 3_600)
        #expect(ChartPlayback(candles: days, speed: 60, clock: clock).speed == 60)
        let set = ChartPlayback(candles: [], speed: 60, clock: clock)
        set.load(days)
        #expect(set.speed == 60)
    }

    /// Between two finer candles nothing traded, so nothing may hint at the next price.
    @Test func gapsInFinerCandlesHoldThePrice() {
        let t = PlaybackSamples.start
        func flat(_ minute: Double, _ price: Double) -> ChartCandle {
            ChartCandle(time: t.addingTimeInterval(minute * 60), open: price, high: price, low: price, close: price, volume: 1)
        }
        let hour = ChartCandle(time: t, open: 100, high: 110, low: 90, close: 110, volume: 4)
        let playback = ChartPlayback(candles: [hour], interval: 3_600,
                                     detail: .candles([flat(5, 105), flat(6, 105), flat(7, 104), flat(50, 110)]), clock: clock)
        for (minute, price, volume) in [(4.9, 100.0, 0.0), (5, 105, 0), (8, 104, 3), (10, 104, 3), (49.9, 104, 3), (50, 110, 3), (59, 110, 4)] {
            playback.seek(to: t.addingTimeInterval(minute * 60))
            let shown = playback.candleBuffer.last!
            #expect(abs(shown.close - price) < 1e-9 && abs(shown.volume - volume) < 1e-9, "minute \(minute): \(shown.close), \(shown.volume)")
            #expect(shown.high == max(100, minute < 5 ? 100 : minute < 50 ? 105 : 110))
        }
    }

    @Test func outsideChangesToTheBufferAreRepaired() {
        let playback = make(PlaybackSamples.candles(100))
        playback.seek(toProgress: 0.505)
        playback.candleBuffer.removeAll()
        playback.step(by: 1)
        expectConsistent(playback)
        playback.candleBuffer.merge(ChartCandle(time: .distantPast, open: 1, high: 1, low: 1, close: 1))
        playback.advance(by: 1)
        expectConsistent(playback)
    }

    @Test func keys() {
        let playback = make(PlaybackSamples.candles(10))
        #expect(playback.handleKey(.space, shift: false) && playback.isPlaying)
        #expect(playback.handleKey(.space, shift: false, isRepeat: true) && playback.isPlaying)
        #expect(playback.handleKey(.rightArrow, shift: true) && playback.speed == 120 && playback.isPlaying)
        #expect(playback.handleKey(.leftArrow, shift: true) && playback.speed == 60)
        #expect(playback.handleKey(.rightArrow, shift: false) && playback.position == 1 && !playback.isPlaying)
        #expect(playback.handleKey(.leftArrow, shift: false) && playback.position == 0)
        #expect(!playback.handleKey("x", shift: false))
    }

    @Test func releasedWhilePlayingStopsItsClock() {
        weak var released: ChartPlayback?
        do {
            let playback = make(PlaybackSamples.candles(10))
            released = playback
            playback.play()
        }
        #expect(released == nil && clock.isRunning)
        clock.tick(after: 0.1)
        #expect(!clock.isRunning)
    }

    /// The display link stands still while the display sleeps, and playback with it.
    nonisolated private static var isDisplayAwake: Bool {
        #if os(macOS)
        CGDisplayIsAsleep(CGMainDisplayID()) == 0
        #else
        true
        #endif
    }

    @Test(.enabled("the display is asleep") { isDisplayAwake }) func theDisplayClockTicksAndStops() async throws {
        let playback = ChartPlayback(candles: PlaybackSamples.candles(1_000))
        let began = ContinuousClock.now
        playback.play()
        // Wait for frames rather than for a time: a busy machine may deliver few of them.
        while playback.position < 0.5, ContinuousClock.now - began < .seconds(30) { try await Task.sleep(for: .milliseconds(20)) }
        playback.pause()
        let reached = playback.position, most = 4 * ((ContinuousClock.now - began) / .seconds(1))
        #expect(reached >= 0.5 && reached <= most)          // 4 candles per second
        try await Task.sleep(for: .milliseconds(100))
        #expect(playback.position == reached)
    }

    @Test func texts() {
        #expect(PlaybackText.multiple(0.25) == "0.25×" && PlaybackText.multiple(60_000).hasSuffix("000×"))
        #expect(PlaybackText.pace(candlesPerSecond: 1) == "1 candle/s")
        #expect(PlaybackText.pace(candlesPerSecond: 250) == "250 candles/s")
        #expect(PlaybackText.pace(candlesPerSecond: 1.0 / 60) == "1 min per candle")
        #expect(PlaybackText.pace(candlesPerSecond: 0.25) == "4 sec per candle")
    }
}

@MainActor
@Suite struct PlaybackViewportTests {
    @Test func glidesWhileFollowingAndStaysPutOtherwise() {
        let playback = ChartPlayback(candles: PlaybackSamples.candles(100), clock: ManualClock())
        var stored = ChartViewport(visibleCount: 40)
        let binding = Binding { stored } set: { stored = $0 }
        func edge() -> Double { playback.gliding(binding).wrappedValue.visibleRange(candleCount: playback.candleBuffer.count).hi }
        // The right edge is the playhead plus the padding, with no step where a candle opens.
        for position in [0.0, 0.01, 0.99, 1, 1.01, 57.3, 100] {
            playback.seek(toProgress: position / 100)
            #expect(abs(edge() - position - ChartViewport.rightPadding) < 1e-9)
        }
        // Writing back (a zoom) keeps following and never stores the glide.
        playback.seek(toProgress: 0.573)
        let glided = playback.gliding(binding)
        glided.wrappedValue.zoom(by: 2)
        #expect(stored == ChartViewport(visibleCount: 20))
        // A pan starts where the chart is drawn, and then stays.
        glided.wrappedValue.pan(byCandles: 10, candleCount: 58)
        #expect(abs(stored.rightEdge! - 55.3) < 1e-9)
        playback.seek(toProgress: 0.9)
        #expect(abs(edge() - 55.3) < 1e-9)
    }
}

@MainActor
@Suite struct PlaybackEmptyViewTests {
    private final class Store { var viewport = ChartViewport(visibleCount: 50, rightEdge: 240) }
    private let store = Store()
    private var binding: Binding<ChartViewport> { Binding { [store] in store.viewport } set: { [store] in store.viewport = $0 } }

    private func shown(_ playback: ChartPlayback) -> (lo: Double, hi: Double) {
        playback.gliding(binding).wrappedValue.visibleRange(candleCount: playback.candleBuffer.count)
    }

    /// The view shows candles 190 to 240.
    @Test func followsAgainOnlyWhenNoCandleIsLeft() {
        let playback = ChartPlayback(candles: PlaybackSamples.candles(300), clock: ManualClock())
        for (position, stays) in [(300.0, true), (240, true), (200, true), (191, true), (190.4, true), (190, false), (100, false), (0, false)] {
            playback.seek(toProgress: position / 300)
            #expect(shown(playback) == (stays ? (190, 240) : (position + 8 - 50, position + 8)), "position \(position)")
        }
        // While playing on, a deliberate pan stays.
        playback.seek(toProgress: 0.7)
        for _ in 0..<50 { playback.advance(by: 0.1); #expect(shown(playback) == (190, 240)) }
        // An empty history has nothing to follow, and keeps the view for the next one.
        playback.load([])
        #expect(shown(playback) == (190, 240))
        // A view before the first candle, and one that makes no sense.
        playback.load(PlaybackSamples.candles(300))
        store.viewport.rightEdge = -3
        #expect(shown(playback) == (-42, 8))
        store.viewport.rightEdge = .nan
        #expect(shown(playback) == (-42, 8))
    }

    private struct Chart: View {
        let playback: ChartPlayback
        let viewport: Binding<ChartViewport>
        var body: some View { ChartView(playback: playback, viewport: viewport) }
    }

    /// The caller's viewport learns that the chart follows again; otherwise the chart would leap back to the old
    /// place once the playhead gets there.
    @Test func theCallersViewportFollowsAgain() async throws {
        let playback = ChartPlayback(candles: PlaybackSamples.candles(300), clock: ManualClock())
        playback.seek(toProgress: 0.9)
        let host = NSHostingView(rootView: Chart(playback: playback, viewport: binding).frame(width: 400, height: 200))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        func settle(until done: () -> Bool) async throws {
            for _ in 0..<500 where !done() {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.viewport.rightEdge == 240)
        playback.seek(toProgress: 0.1)
        try await settle { store.viewport.rightEdge == nil }
        #expect(store.viewport == ChartViewport(visibleCount: 50))
        playback.seek(toProgress: 0.9)
        #expect(shown(playback) == (228, 278))

        // Also when the chart appears with a view that has no candles.
        store.viewport.rightEdge = 1_000
        let second = NSHostingView(rootView: Chart(playback: playback, viewport: binding).frame(width: 400, height: 200))
        second.frame = host.frame
        for _ in 0..<500 where store.viewport.rightEdge != nil {
            second.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.viewport.rightEdge == nil)
    }
}

@MainActor
@Suite struct PlaybackRenderingTests {
    private func renderer(_ playback: ChartPlayback, visible: Double = 60) throws -> (ChartRenderer, ChartLiveState) {
        let renderer = ChartRenderer()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candleBuffer = playback.candleBuffer
        renderer.viewport = ChartViewport(visibleCount: visible)
        let state = ChartLiveState()
        renderer.liveState = state
        var effects = ChartEffects.standard
        effects.set(.float(0.6), "live", "smoothing")
        effects.set(.float(1.5), "live", "axisSmoothing")
        effects.set(.float(0), "live", "pulse")
        renderer.effects = effects
        return (renderer, state)
    }

    private func frame(_ renderer: ChartRenderer, animated: Bool = true) throws -> [UInt8] {
        renderer.notifyCandleBufferChanged()
        return try ChartRendererTests.pixels(try #require(
            animated ? renderer.animatedSnapshot(width: 600, height: 300) : renderer.snapshot(width: 600, height: 300)))
    }

    /// The first on-screen frame after a seek must be the finished picture: no easing from the old place.
    @Test func seekingSnaps() throws {
        let playback = ChartPlayback(candles: PlaybackSamples.candles(400), leadIn: 200, clock: ManualClock())
        let (renderer, _) = try renderer(playback)
        _ = try frame(renderer)
        // Within the candle, to the next one, and far away: the cases the renderer would ease, ease and snap.
        for position in [200.1, 200.7, 201.2, 200.9, 202, 201, 330.5, 40.25] {
            playback.seek(toProgress: position / 400)
            usleep(12_000)
            let shown = try frame(renderer)
            let fresh = try self.renderer(playback).0
            #expect(shown == (try frame(fresh, animated: false)), "position \(position)")
        }
    }

    /// While playing, a new high moves the axis over several frames.
    @Test func playingEases() throws {
        var candles = PlaybackSamples.candles(300)
        candles[250].high += 4_000
        candles[250].close += 3_900
        let playback = ChartPlayback(candles: candles, speed: 120, leadIn: 250, clock: ManualClock())
        let (renderer, state) = try renderer(playback)
        _ = try frame(renderer)
        let before = state.snapshot.axisMax!
        playback.advance(by: 0.499)                     // the candle is nearly done
        usleep(12_000)
        _ = try frame(renderer)
        let early = state.snapshot.axisMax!
        _ = try frame(renderer, animated: false)
        let settled = state.snapshot.axisMax!
        #expect(before < early && early < settled - 1_000)
    }

    /// Many candles in one frame are still the same data moving on, not a new data set to snap to.
    @Test func fastPlaybackEasesTheAxisToo() throws {
        var candles = PlaybackSamples.candles(300)
        candles[205].high += 9_000
        let playback = ChartPlayback(candles: candles, speed: 60 * 40, leadIn: 200, clock: ManualClock())
        let (renderer, state) = try renderer(playback, visible: 200)
        for _ in 0..<2 { playback.advance(by: 0.001); _ = try frame(renderer) }
        let before = state.snapshot.axisMax!
        playback.advance(by: 0.2)                       // 8 candles
        usleep(12_000)
        _ = try frame(renderer)
        let early = state.snapshot.axisMax!
        _ = try frame(renderer, animated: false)
        #expect(before < early && early < state.snapshot.axisMax! - 100)
    }

    /// With a new candle in every frame, each must be drawn at its own close, not still growing from its open.
    @Test func fastPlaybackDrawsFinishedCandles() throws {
        let playback = ChartPlayback(candles: PlaybackSamples.candles(300), speed: 60 * 60, leadIn: 200, clock: ManualClock())
        let (renderer, state) = try renderer(playback)
        _ = try frame(renderer)
        var missing = 0.0, moved = 0.0
        for _ in 0..<40 {
            playback.advance(by: 1.0 / 60)
            usleep(12_000)
            _ = try frame(renderer)
            let shown = state.snapshot, newest = playback.candleBuffer.last!
            missing += abs(shown.axisMin! + shown.yFraction * (shown.axisMax! - shown.axisMin!) - newest.close)
            moved += abs(newest.close - newest.open)
        }
        #expect(missing < moved * 0.1)
    }

    @Test func motionLimitsTheSmoothing() {
        let live = ChartBufferMotion()
        #expect(live.candleSmoothing(0.6) == 0.6 && live.axisSmoothing(1.5, visibleCount: 100) == 1.5)
        let slow = ChartBufferMotion(candlesPerSecond: 0.5), fast = ChartBufferMotion(candlesPerSecond: 100)
        #expect(slow.candleSmoothing(0.12) == 0.12 && slow.axisSmoothing(0.35, visibleCount: 100) == 0.35)
        #expect(fast.candleSmoothing(0.12) == 0.005 && fast.axisSmoothing(0.35, visibleCount: 100) == 0.05)
    }

    /// The render thread may see a seek's motion before the seek's data. The snap must wait for the data.
    @Test func aJumpWaitsForItsData() {
        var motion = ChartBufferMotion()
        let seek = ChartBufferMotion(lastJump: 8, candlesPerSecond: 1)
        let snaps = [7, 8, 9].map { motion.adopt(seek, synced: $0) }
        #expect(snaps == [false, true, false])
        #expect(motion == seek)
    }

    /// At high speed the axis keeps up: the newest candle is never drawn outside of the chart for long.
    @Test func fastPlaybackStaysInTheFrame() throws {
        for perSecond in [20.0, 200, 2_000] {
            let playback = ChartPlayback(candles: PlaybackSamples.candles(20_000), speed: perSecond * 60, leadIn: 500, clock: ManualClock())
            let (renderer, state) = try renderer(playback, visible: 140)
            _ = try frame(renderer)
            var outside = 0, moved = 0, lastAxis = 0.0
            var last = CFAbsoluteTimeGetCurrent()
            for _ in 0..<120 {
                usleep(6_000)
                let now = CFAbsoluteTimeGetCurrent()
                // The renderer eases by at most 0.1 s per frame, so a stalled test machine must not move further either.
                playback.advance(by: min(now - last, 0.1))
                last = now
                _ = try frame(renderer)
                let axis = state.snapshot
                if !axis.isVisible { outside += 1 }
                if axis.axisMax! != lastAxis { moved += 1 }
                lastAxis = axis.axisMax!
            }
            #expect(outside <= 2, "\(perSecond) candles per second: \(outside) of 120 frames")
            #expect(moved > 10)
        }
    }

    /// The chart after any mix of playing and seeking is the chart of a fresh renderer with the same candles.
    @Test func buffersStayInSync() throws {
        let playback = ChartPlayback(candles: PlaybackSamples.candles(800), leadIn: 100, clock: ManualClock())
        let (renderer, _) = try renderer(playback)
        var rng = SeededGenerator(seed: 5)
        for i in 0..<60 {
            if i % 3 == 0 { playback.seek(toProgress: Double.random(in: 0...1, using: &rng)) }
            else { playback.advance(by: Double.random(in: 0...3, using: &rng)) }
            _ = try frame(renderer)
        }
        for _ in 0..<3 { _ = try frame(renderer, animated: false) }
        let fresh = try self.renderer(playback).0
        #expect(try frame(renderer, animated: false) == frame(fresh, animated: false))
    }

    /// The forming candle is drawn at the playhead: nothing to its right, its own color at its place.
    @Test func theFormingCandleIsDrawnAtThePlayhead() throws {
        var candles = PlaybackSamples.candles(30)
        for i in candles.indices {                      // all down, except the one that forms
            candles[i].open = 100; candles[i].close = 98; candles[i].high = 101; candles[i].low = 97
        }
        candles[20].close = 101
        let playback = ChartPlayback(candles: candles, detail: .trades([.init(time: candles[20].time, price: 101, size: 1)]), clock: ManualClock())
        playback.seek(toProgress: 20.5 / 30)
        let (renderer, _) = try renderer(playback, visible: 30)
        var effects = renderer.effects
        for id in ["live", "grid", "volume"] { effects.setEnabled(false, id) }
        renderer.effects = effects
        var viewport = ChartViewport(visibleCount: 30)
        viewport = playback.gliding(Binding { viewport } set: { viewport = $0 }).wrappedValue
        renderer.viewport = viewport
        let pixels = try frame(renderer, animated: false)
        // 30 slots of 20 px; the right edge is at 28.5, so candle 20 covers 21.5 to 22.5 slots less: x 430...450.
        func colors(_ columns: Range<Int>) -> (up: Int, down: Int) {
            var up = 0, down = 0
            for y in 0..<300 { for x in columns {
                let i = (y * 600 + x) * 4
                if pixels[i + 1] > 150 && pixels[i] < 100 { up += 1 }
                if pixels[i] > 180 && pixels[i + 1] < 120 { down += 1 }
            } }
            return (up, down)
        }
        #expect(colors(430..<450).up > 500 && colors(430..<450).down == 0)
        #expect(colors(0..<430).up == 0 && colors(0..<430).down > 5_000)
        #expect(colors(450..<600) == (0, 0))
    }
}
