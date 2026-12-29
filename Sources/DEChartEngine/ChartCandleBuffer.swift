import Foundation
import os

/// How a buffer's changes should look on screen. Playback sets it; without it the renderer goes by the candle count.
struct ChartBufferMotion: Equatable, Sendable {
    /// The last version that must be shown at once instead of eased to (a seek or a step). 0 is none.
    var lastJump: UInt64 = 0
    /// Playback speed. 0 when the buffer isn't driven by playback.
    var candlesPerSecond = 0.0

    /// Market time at the playhead, or nil when playback has no history.
    var time: Date?
    /// Seconds of market time per candle, known before a second candle shows it.
    var interval: TimeInterval?

    var isPlayback: Bool { candlesPerSecond > 0 }

    /// Nothing after this time, in milliseconds, has happened yet. Nil without playback.
    var limitMs: Int64? {
        guard isPlayback else { return nil }
        guard let ms = time.map({ $0.timeIntervalSince1970 * 1000 }), ms.isFinite, abs(ms) < 1e17 else { return .min }
        return Int64((ms + 1e-3).rounded(.down)) // a double can fall just short of a whole millisecond
    }

    /// Takes over the buffer's motion after a sync up to `version`. Returns whether that data must be shown at once.
    /// A jump that arrived after the sync belongs to the next one.
    mutating func adopt(_ new: ChartBufferMotion, synced version: UInt64) -> Bool {
        var new = new
        if new.lastJump > version { new.lastJump = lastJump }
        defer { self = new }
        return new.lastJump != lastJump
    }

    /// The forming candle must land well before the next one opens, or fast playback draws half-grown candles.
    func candleSmoothing(_ smoothing: Double) -> Double {
        isPlayback ? min(smoothing, 0.5 / candlesPerSecond) : smoothing
    }

    /// The axis must be much faster than the data moves through the view, or candles leave the top and bottom.
    func axisSmoothing(_ smoothing: Double, visibleCount: Double) -> Double {
        isPlayback ? min(smoothing, 0.05 * visibleCount / candlesPerSecond) : smoothing
    }
}

/// Thread-safe, versioned candle storage designed for high-frequency live ticks.
///
/// Unlike passing a plain `[ChartCandle]` value across SwiftUI and Metal on every tick—which triggers
/// Swift copy-on-write and clones up to 5,000 candles whenever the producer mutates its working array—
/// `ChartCandleBuffer` owns a single contiguous storage buffer and tracks a monotonic `version` plus a
/// bounded log of modified tail indices (`dirtyFrom`). Consumers such as `ChartRenderCore` synchronize
/// only the changed tail (typically 1 candle per live trade tick).
public final class ChartCandleBuffer: @unchecked Sendable {
    private struct Edit {
        var version: UInt64
        var dirtyFrom: Int
    }

    private struct State {
        var storage: [ChartCandle]
        var version: UInt64 = 0
        var maxCandles: Int
        var edits: [Edit] = []
        var motion = ChartBufferMotion()
    }

    /// Maximum number of recent version deltas retained before a lagging reader falls back to a full sync.
    private static let maxEditLog = 64

    private let state: OSAllocatedUnfairLock<State>

    /// Creates a candle buffer capped at `maxCandles` (default 5,000).
    public init(candles: [ChartCandle] = [], maxCandles: Int = 5_000) {
        let cap = max(1, maxCandles)
        let initial = candles.count > cap ? Array(candles.suffix(cap)) : candles
        self.state = OSAllocatedUnfairLock(initialState: State(storage: initial, version: initial.isEmpty ? 0 : 1, maxCandles: cap))
    }

    /// Maximum number of candles retained in the buffer.
    public var maxCandles: Int { state.withLock { $0.maxCandles } }

    /// Current candle count.
    public var count: Int { state.withLock { $0.storage.count } }

    /// `true` when no candles are stored.
    public var isEmpty: Bool { state.withLock { $0.storage.isEmpty } }

    /// Monotonically increasing revision bumped on every mutation.
    public var version: UInt64 { state.withLock { $0.version } }

    /// First candle in the buffer, if any.
    public var first: ChartCandle? { state.withLock { $0.storage.first } }

    /// Newest candle in the buffer, if any.
    public var last: ChartCandle? { state.withLock { $0.storage.last } }

    /// Returns the candle at `index`, or `nil` if out of bounds.
    public func candle(at index: Int) -> ChartCandle? {
        state.withLock { s in
            guard index >= 0 && index < s.storage.count else { return nil }
            return s.storage[index]
        }
    }

    /// Returns a value-type copy of all candles (for snapshots, exports, or tests).
    public func snapshot() -> [ChartCandle] {
        state.withLock { $0.storage }
    }

    /// Executes a read-only closure against the internal buffer without copying.
    public func withCandles<R>(_ body: ([ChartCandle]) throws -> R) rethrows -> R {
        try state.withLockUnchecked { try body($0.storage) }
    }

    /// Replaces the entire candle series in place, capping to `maxCandles`.
    @discardableResult
    public func replaceAll(_ candles: [ChartCandle]) -> UInt64 {
        state.withLock { s in
            if candles.count > s.maxCandles {
                s.storage = Array(candles.suffix(s.maxCandles))
            } else {
                s.storage = candles
            }
            return recordEdit(&s, dirtyFrom: 0)
        }
    }

    /// Removes all candles.
    @discardableResult
    public func removeAll() -> UInt64 {
        state.withLock { s in
            guard !s.storage.isEmpty else { return s.version }
            s.storage.removeAll(keepingCapacity: true)
            return recordEdit(&s, dirtyFrom: 0)
        }
    }

    /// Replaces the tail starting at `dirtyFrom` with `tail` in place (no copy-on-write of unchanged prefix).
    @discardableResult
    public func applyTail<C: Collection>(from dirtyFrom: Int, candles tail: C) -> UInt64 where C.Element == ChartCandle {
        state.withLockUnchecked { s in
            let clamped = min(max(0, dirtyFrom), s.storage.count)
            s.storage.removeSubrange(clamped...)
            s.storage.append(contentsOf: tail)
            var effectiveDirty = clamped
            if s.storage.count > s.maxCandles {
                s.storage.removeFirst(s.storage.count - s.maxCandles)
                effectiveDirty = 0
            }
            return recordEdit(&s, dirtyFrom: effectiveDirty)
        }
    }

    /// `applyTail` for ChartPlayback: complete candles, then the forming one, with how the change should look.
    func applyPlayback(from dirtyFrom: Int, complete: ArraySlice<ChartCandle>, forming: ChartCandle?, jumps: Bool,
                       candlesPerSecond: Double, time: Date?, interval: TimeInterval) -> UInt64 {
        state.withLock { s in
            let start = min(max(0, dirtyFrom), s.storage.count)
            s.storage.removeSubrange(start...)
            s.storage.append(contentsOf: complete)
            if let forming { s.storage.append(forming) }
            let version = recordEdit(&s, dirtyFrom: start)
            s.motion.candlesPerSecond = candlesPerSecond
            s.motion.time = time
            s.motion.interval = interval
            if jumps { s.motion.lastJump = version }
            return version
        }
    }

    var motion: ChartBufferMotion { state.withLock { $0.motion } }

    /// Merges a single incoming candle by timestamp in place (O(1) for the common live-tick update or append).
    @discardableResult
    public func merge(_ candle: ChartCandle) -> UInt64 {
        state.withLock { s in
            if let last = s.storage.last {
                if candle.time == last.time {
                    let idx = s.storage.count - 1
                    s.storage[idx] = candle
                    return recordEdit(&s, dirtyFrom: idx)
                }
                if candle.time < last.time {
                    var dirty: Int
                    if let i = s.storage.lastIndex(where: { $0.time <= candle.time }) {
                        if s.storage[i].time == candle.time {
                            s.storage[i] = candle
                            dirty = i
                        } else {
                            s.storage.insert(candle, at: i + 1)
                            dirty = i + 1
                        }
                    } else if s.storage.count < s.maxCandles {
                        s.storage.insert(candle, at: 0)
                        dirty = 0
                    } else {
                        return s.version
                    }
                    if s.storage.count > s.maxCandles {
                        s.storage.removeFirst(s.storage.count - s.maxCandles)
                        dirty = 0
                    }
                    return recordEdit(&s, dirtyFrom: dirty)
                }
            }
            let appendIdx = s.storage.count
            s.storage.append(candle)
            var dirty = appendIdx
            if s.storage.count > s.maxCandles {
                s.storage.removeFirst(s.storage.count - s.maxCandles)
                dirty = 0
            }
            return recordEdit(&s, dirtyFrom: dirty)
        }
    }

    /// Synchronizes only the changed tail since `lastVersion` into `target`.
    /// Returns `(newVersion, dirtyFrom)` if anything changed, or `nil` when `target` is already up to date.
    func sync(since lastVersion: UInt64?, into target: inout [ChartCandle]) -> (version: UInt64, dirtyFrom: Int)? {
        enum Delta {
            case upToDate
            case incremental(version: UInt64, start: Int, tail: [ChartCandle])
            case full(version: UInt64, all: [ChartCandle])
        }
        let targetCount = target.count
        let delta: Delta = state.withLock { s in
            if let lastVersion, s.version == lastVersion { return .upToDate }
            if let lastVersion,
               lastVersion != 0,
               lastVersion < s.version,
               let firstEdit = s.edits.first,
               lastVersion >= firstEdit.version - 1 {
                var minDirty = s.storage.count
                for edit in s.edits where edit.version > lastVersion {
                    if edit.dirtyFrom < minDirty { minDirty = edit.dirtyFrom }
                }
                let start = min(minDirty, targetCount, s.storage.count)
                let tail = start < s.storage.count ? Array(s.storage[start...]) : []
                return .incremental(version: s.version, start: start, tail: tail)
            }
            return .full(version: s.version, all: s.storage)
        }
        switch delta {
        case .upToDate:
            return nil
        case let .incremental(version, start, tail):
            if start < target.count {
                target.removeSubrange(start...)
            }
            if !tail.isEmpty {
                target.append(contentsOf: tail)
            }
            return (version, start)
        case let .full(version, all):
            target = all
            return (version, 0)
        }
    }

    private func recordEdit(_ s: inout State, dirtyFrom: Int) -> UInt64 {
        s.version &+= 1
        if s.version == 0 { s.version = 1 }
        s.edits.append(Edit(version: s.version, dirtyFrom: dirtyFrom))
        if s.edits.count > Self.maxEditLog {
            s.edits.removeFirst(s.edits.count - Self.maxEditLog)
        }
        return s.version
    }
}
