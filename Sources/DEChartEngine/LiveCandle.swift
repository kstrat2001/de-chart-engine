import Foundation
import simd

/// Frame-rate independent easing for the forming candle.
///
/// Each frame moves a value a fraction of the way to its target: `1 - exp(-dt / tau)`. Two steps of dt/2
/// land exactly where one step of dt does, so 60, 120 or 240 Hz look the same. `smoothing` is the time
/// to cover about 95% of a jump (tau = smoothing / 3).
enum LiveCandleEasing {
    static func alpha(dt: Double, smoothing: Double) -> Double {
        guard smoothing > 1e-4 else { return 1 }
        guard dt > 0 else { return 0 }
        return 1 - exp(-dt * 3 / smoothing)
    }

    /// Moves `current` (open, high, low, close) toward `target`. Settles exactly once every component is
    /// within `epsilon`, and keeps the wick around the body, so a growing candle never draws a body outside it.
    static func step(_ current: SIMD4<Double>, toward target: SIMD4<Double>, dt: Double, smoothing: Double,
                     epsilon: Double) -> (value: SIMD4<Double>, settled: Bool) {
        let a = alpha(dt: dt, smoothing: smoothing)
        var next = current + (target - current) * a
        if all(abs(target - next) .<= SIMD4(repeating: epsilon)) { return (target, true) }
        next.y = max(next.y, next.x, next.w)
        next.z = min(next.z, next.x, next.w)
        return (next, false)
    }
}

/// The drawn open/high/low/close of the candles that are still moving: the newest one, and the one before it
/// while it eases to its final values after a rollover. Everything else is drawn from the uploaded targets.
struct LiveCandleAnimator {
    private(set) var displayed: [Int: SIMD4<Double>] = [:]
    private var lastIndex: Int?

    /// Advances every moving candle by `dt` seconds. Returns the indices that stopped moving (or were dropped),
    /// which the caller must rewrite from the uploaded targets.
    mutating func advance(count: Int, target: (Int) -> SIMD4<Double>, dt: Double, smoothing: Double, epsilon: Double) -> [Int] {
        var retired: [Int] = []
        guard count > 0 else { return reset() }
        let newest = count - 1
        if let last = lastIndex, newest == last + 1 {
            // A new candle: it grows from its open instead of appearing at its final size.
            let open = target(newest).x
            displayed[newest] = SIMD4(repeating: open)
        } else if lastIndex != newest {
            // First data, a different symbol, or a jump: show the targets right away.
            retired = Array(displayed.keys)
            displayed = [newest: target(newest)]
        } else if displayed[newest] == nil {
            displayed[newest] = target(newest)
        }
        lastIndex = newest

        for (index, value) in displayed {
            guard index < count else { displayed[index] = nil; retired.append(index); continue }
            let (next, settled) = LiveCandleEasing.step(value, toward: target(index), dt: dt, smoothing: smoothing, epsilon: epsilon)
            displayed[index] = next
            // The newest candle stays tracked while it forms; older ones retire once they land.
            if settled && index != newest { displayed[index] = nil; retired.append(index) }
        }
        return retired
    }

    /// Stops animating (effect switched off, or no data). Returns the indices to rewrite.
    mutating func reset() -> [Int] {
        defer { displayed = [:]; lastIndex = nil }
        return Array(displayed.keys)
    }
}

/// What the live-price label needs from the render thread: where the last price sits and its direction.
/// The renderer writes it every frame; the SwiftUI label reads it every frame, so the label follows the easing line.
public final class ChartLiveState: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        public var isVisible = false
        /// 0 at the bottom of the chart, 1 at the top.
        public var yFraction = 0.0
        public var price = 0.0
        public var isUp = true
        /// Decimals of the price: the market's own, and never fewer than the axis labels have.
        public var fractionDigits = 2
        /// The price range the renderer drew this frame (eased), for the axis labels. Nil until the first frame.
        public var axisMin: Double?
        public var axisMax: Double?

        /// Returns true when two snapshots are visually indistinguishable so sub-pixel floating-point jitter
        /// never triggers unnecessary main-thread SwiftUI overlay redraws.
        public func isEffectivelyEqual(to other: Snapshot) -> Bool {
            guard isVisible == other.isVisible,
                  isUp == other.isUp,
                  fractionDigits == other.fractionDigits else { return false }

            // Sub-0.01 pt on a 1000 pt chart is invisible; suppress tiny floating-point noise.
            if yFraction.isFinite != other.yFraction.isFinite { return false }
            if yFraction.isFinite && abs(yFraction - other.yFraction) >= 1e-5 { return false }

            if price.isFinite != other.price.isFinite { return false }
            if price.isFinite {
                let priceTol = pow(10.0, -Double(min(max(fractionDigits, 0), 20) + 2))
                if abs(price - other.price) >= priceTol { return false }
            }

            switch (axisMin, other.axisMin, axisMax, other.axisMax) {
            case (nil, nil, nil, nil):
                return true
            case let (aMin?, bMin?, aMax?, bMax?):
                let aFinite = aMin.isFinite && aMax.isFinite
                let bFinite = bMin.isFinite && bMax.isFinite
                guard aFinite == bFinite else { return false }
                guard aFinite else { return true }
                let span = max(abs(aMax - aMin), abs(bMax - bMin), 1e-12)
                let axisTol = span * 1e-9
                return abs(aMin - bMin) <= axisTol && abs(aMax - bMax) <= axisTol
            default:
                return false
            }
        }
    }

    /// Telemetry counters for verifying idle vs. live main-thread overlay dispatch frequency.
    public struct Metrics: Sendable, Equatable {
        /// Total number of render-thread calls to `set(_:)`.
        public var setCalls: Int = 0
        /// Number of main-thread observer notifications scheduled.
        public var notificationsSent: Int = 0
        /// Number of `set(_:)` calls suppressed because the snapshot was unchanged or already queued.
        public var suppressedCalls: Int = 0
    }

    private let lock = NSLock()
    private var snapshotValue = Snapshot()
    private var cachedText = ""
    private var cachedKey: (Double, Int)?
    private var metricsValue = Metrics()

    public init() {}

    public var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshotValue
    }

    /// Snapshot of current dispatch/suppression metrics.
    public var metrics: Metrics {
        lock.lock(); defer { lock.unlock() }
        return metricsValue
    }

    /// Resets telemetry counters to zero.
    public func resetMetrics() {
        lock.lock()
        metricsValue = Metrics()
        lock.unlock()
    }

    // Observers (SwiftUI overlays) are told on the main queue only when the snapshot meaningfully changes,
    // so an idle chart causes zero per-frame main-thread work. At most one notification is queued at a time.
    private var observers: [UUID: @MainActor @Sendable () -> Void] = [:]
    private var notificationPending = false

    func set(_ value: Snapshot) {
        lock.lock()
        metricsValue.setCalls &+= 1
        let changed = !snapshotValue.isEffectivelyEqual(to: value)
        if changed {
            snapshotValue = value
        }
        let notify = changed && !notificationPending && !observers.isEmpty
        if notify {
            notificationPending = true
            metricsValue.notificationsSent &+= 1
        } else {
            metricsValue.suppressedCalls &+= 1
        }
        lock.unlock()
        guard notify else { return }
        DispatchQueue.main.async { [self] in
            lock.lock()
            notificationPending = false
            let callbacks = Array(observers.values)
            lock.unlock()
            MainActor.assumeIsolated { for callback in callbacks { callback() } }
        }
    }

    /// Calls handler on the main actor whenever the snapshot changes. Returns a token for removeObserver(_:).
    @MainActor
    func addObserver(_ handler: @escaping @MainActor @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock(); observers[id] = handler; lock.unlock()
        return id
    }

    @MainActor
    func removeObserver(_ id: UUID) {
        lock.lock(); observers[id] = nil; lock.unlock()
    }

    var observerCount: Int {
        lock.lock(); defer { lock.unlock() }
        return observers.count
    }

    /// The price as text, formatted once per change.
    public var text: String {
        lock.lock(); defer { lock.unlock() }
        let key = (snapshotValue.price, snapshotValue.fractionDigits)
        if let cachedKey, cachedKey == key { return cachedText }
        cachedKey = key
        cachedText = snapshotValue.price.formatted(.number.precision(.fractionLength(snapshotValue.fractionDigits)))
        return cachedText
    }
}

/// The price axis as drawn: eases toward the auto-fit range when the data changes it, and snaps when the
/// view itself changes (pan, zoom, series, new data set), so navigation never lags.
struct PriceCamera {
    struct Key: Equatable {
        var visibleCount: Double
        var rightEdge: Double?
        var series: ChartSeries
        var candles: Int
        var line: Int
    }

    private(set) var min: Double?
    private(set) var max: Double?
    private var key: Key?
    private(set) var isMoving = false
    private(set) var isManual = false

    /// Returns the range to draw this frame. When `manualRange` is valid, switches to manual scale
    /// and holds that exact range until `manualRange` is cleared back to `nil` (auto-fit).
    mutating func update(target: (min: Double, max: Double), manualRange: (min: Double, max: Double)? = nil,
                         key newKey: Key, dt: Double, smoothing: Double, animate: Bool) -> (min: Double, max: Double) {
        defer { key = newKey }
        if let manual = manualRange, ChartViewport.isValidPriceRange(min: manual.min, max: manual.max) {
            min = manual.min
            max = manual.max
            isMoving = false
            isManual = true
            return manual
        }
        let wasManual = isManual
        isManual = false
        guard ChartViewport.isValidPriceRange(min: target.min, max: target.max) else {
            if let oldMin = min, let oldMax = max, ChartViewport.isValidPriceRange(min: oldMin, max: oldMax) {
                isMoving = false
                return (oldMin, oldMax)
            }
            isMoving = false
            return (0, 1)
        }
        guard !wasManual, animate, smoothing > 1e-4, let oldMin = min, let oldMax = max, let old = key,
              old.visibleCount == newKey.visibleCount, old.rightEdge == newKey.rightEdge, old.series == newKey.series,
              abs(old.candles - newKey.candles) <= 1, abs(old.line - newKey.line) <= 1,
              // A different market or a reload: the ranges don't overlap at all.
              target.min <= oldMax, target.max >= oldMin else {
            min = target.min; max = target.max; isMoving = false
            return target
        }
        let a = LiveCandleEasing.alpha(dt: dt, smoothing: smoothing)
        var nextMin = oldMin + (target.min - oldMin) * a
        var nextMax = oldMax + (target.max - oldMax) * a
        let epsilon = (target.max - target.min) * 2e-4
        if abs(target.min - nextMin) <= epsilon { nextMin = target.min }
        if abs(target.max - nextMax) <= epsilon { nextMax = target.max }
        min = nextMin; max = nextMax
        isMoving = nextMin != target.min || nextMax != target.max
        return (nextMin, nextMax)
    }

    mutating func reset() { min = nil; max = nil; key = nil; isMoving = false; isManual = false }
}
